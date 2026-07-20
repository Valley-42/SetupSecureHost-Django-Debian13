#!/bin/bash
# ==============================================================================
# app_setup: Python Application Deployment & Reverse Proxy Setup
# ==============================================================================

set -e
set -o pipefail

# =======================
# Pre-Execution Checks
# =======================

# Must run as root
if [ "$EUID" -ne 0 ]; then
   echo "[!] This script must be run as root. Exiting."
   exit 1
fi

# Must be Debian 13 (Trixie)
if [ -f /etc/os-release ]; then
   # shellcheck source=/dev/null
   . /etc/os-release
   if [ "$ID" != "debian" ] || [ "$VERSION_ID" != "13" ]; then
       echo "[!] This script is designed for Debian 13 (Trixie). Current OS: $PRETTY_NAME"
       exit 1
   fi
else
   echo "[!] Cannot verify Debian version (/etc/os-release missing). Exiting."
   exit 1
fi

# Configuration variables
DOMAIN="host.com"
ADMIN_EMAIL="admin@host.com"
APP_USER="django_runner"
APP_DIR="/var/www/$DOMAIN"
GIT_REPO_URL=""
WSGI_MODULE="wsgi:application"
PROJECT_SUBDIR=""
SSL_ZIP_PATH=""

clear
echo "=============================================================="
echo " Python Application Deployment Script"
echo "=============================================================="
echo ""
echo "Domain:               $DOMAIN"
echo "Admin Email:          $ADMIN_EMAIL"
echo "Application User:     $APP_USER"
echo "Application Root:     $APP_DIR"
echo ""
if [ -n "$GIT_REPO_URL" ]; then
   echo "Git Repository:       $GIT_REPO_URL"
   if [ -n "$PROJECT_SUBDIR" ]; then
       echo "Project Subdirectory: $PROJECT_SUBDIR"
   fi
else
   echo "Git Repository:       (none - base Django will be installed)"
fi
if [ -n "$SSL_ZIP_PATH" ] && [ -f "$SSL_ZIP_PATH" ]; then
   echo "Custom SSL Bundle:    $SSL_ZIP_PATH"
else
   echo "SSL:                  Let's Encrypt via Certbot"
fi
echo ""
echo "=============================================================="
echo "Actions:"
echo "  - Create unprivileged user '$APP_USER'"
echo "  - Set up Python virtual environment (PEP 668 compliant)"
echo "  - Clone Git repo and install dependencies (if provided)"
echo "  - Configure Gunicorn with systemd sandboxing"
echo "  - Set up Nginx as reverse proxy with rate limiting"
echo "  - Enable SSL (Porkbun or Let's Encrypt)"
echo ""
read -r -p "Type 'y' or 'yes' to proceed, anything else to abort: " confirm
case "$confirm" in
   [yY]|[yY][eE][sS])
       echo "[*] Proceeding with deployment..."
       ;;
   *)
       echo "[!] Aborted by user."
       exit 0
       ;;
esac

# =======================
# Self-Verification (Shellcheck)
# =======================
echo "[*] Performing self-verification with shellcheck..."
if ! command -v shellcheck &> /dev/null; then
   echo "[*] Shellcheck not found. Installing..."
   apt-get update -qq && apt-get install -y shellcheck
fi

if shellcheck "$0"; then
   echo "[*] Shellcheck passed! Syntax is clean. Proceeding with deployment..."
else
   echo "[!] CRITICAL ERROR: Shellcheck found syntax issues in this script."
   exit 1
fi

# =======================
# Provisioning Application User and Virtual Environment
# =======================
echo "[*] Provisioning Application User and Virtual Environment..."
useradd -m -s /sbin/nologin "$APP_USER" || true
mkdir -p "$APP_DIR"

chown -R "$APP_USER":"$APP_USER" "$APP_DIR"
usermod -a -G www-data "$APP_USER"
chmod 750 "$APP_DIR"

sudo -u "$APP_USER" bash -c "python3 -m venv $APP_DIR/venv"
sudo -u "$APP_USER" bash -c "$APP_DIR/venv/bin/pip install --upgrade pip setuptools wheel gunicorn"

EXEC_PATH="$APP_DIR"

if [ -n "$GIT_REPO_URL" ]; then
   echo "[*] Cloning code from Git repository..."
   if [ -d "$APP_DIR/src" ]; then
       rm -rf "$APP_DIR/src"
   fi
   sudo -u "$APP_USER" bash -c "git clone \"$GIT_REPO_URL\" \"$APP_DIR/src\""

   if [ -n "$PROJECT_SUBDIR" ]; then
       EXEC_PATH="$APP_DIR/src/$PROJECT_SUBDIR"
   else
       EXEC_PATH="$APP_DIR/src"
   fi

   echo "[*] Installing dependencies and running Django configuration..."
   if [ -f "$EXEC_PATH/requirements.txt" ]; then
       sudo -u "$APP_USER" bash -c "$APP_DIR/venv/bin/pip install -r \"$EXEC_PATH/requirements.txt\""
   fi

   if [ -f "$EXEC_PATH/manage.py" ]; then
       sudo -u "$APP_USER" bash -c "cd \"$EXEC_PATH\" && $APP_DIR/venv/bin/python manage.py migrate || true"
       sudo -u "$APP_USER" bash -c "cd \"$EXEC_PATH\" && $APP_DIR/venv/bin/python manage.py collectstatic --noinput || true"
   fi
else
   echo "[*] No Git URL provided. Installing base Django..."
   sudo -u "$APP_USER" bash -c "$APP_DIR/venv/bin/pip install django"
fi

# =======================
# Gunicorn systemd Service
# =======================
echo "[*] Generating systemd service for Gunicorn..."
cat <<EOF > "/etc/systemd/system/gunicorn-$DOMAIN.service"
[Unit]
Description=Gunicorn daemon serving $DOMAIN
After=network.target

[Service]
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$EXEC_PATH
ExecStart=$APP_DIR/venv/bin/gunicorn --workers 3 --bind unix:$APP_DIR/gunicorn.sock --group www-data --umask 007 $WSGI_MODULE

ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
ReadWritePaths=$APP_DIR

Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

# =======================
# Nginx Configuration
# =======================
echo "[*] Configuring Nginx Security and Proxy Rules..."

cat <<EOF > /etc/nginx/conf.d/rate-limiting.conf
limit_req_zone \$binary_remote_addr zone=general:10m rate=10r/s;
limit_conn_zone \$binary_remote_addr zone=addr:10m;
EOF

if [ -n "$SSL_ZIP_PATH" ] && [ -f "$SSL_ZIP_PATH" ]; then
   echo "[*] Custom SSL Zip Bundle provided. Preparing Nginx for Porkbun certificates..."
   mkdir -p "/etc/ssl/$DOMAIN"
   unzip -o "$SSL_ZIP_PATH" -d "/etc/ssl/$DOMAIN"
   chown -R root:root "/etc/ssl/$DOMAIN"
   for file in "/etc/ssl/$DOMAIN"/*; do
       [ -f "$file" ] && chmod 600 "$file"
   done

   cat <<EOF > "/etc/nginx/sites-available/$DOMAIN"
server {
   listen 80;
   listen [::]:80;
   server_name $DOMAIN www.$DOMAIN;
   return 301 https://\$host\$request_uri;
}

server {
   listen 443 ssl http2;
   listen [::]:443 ssl http2;
   server_name $DOMAIN www.$DOMAIN;

   ssl_certificate /etc/ssl/$DOMAIN/domain.cert.pem;
   ssl_certificate_key /etc/ssl/$DOMAIN/private.key.pem;
   ssl_trusted_certificate /etc/ssl/$DOMAIN/intermediate.cert.pem;

   limit_req zone=general burst=20 nodelay;
   limit_conn addr 20;

   client_body_timeout 10s;
   client_header_timeout 10s;
   keepalive_timeout 15s;

   add_header X-Frame-Options "SAMEORIGIN" always;
   add_header X-XSS-Protection "1; mode=block" always;
   add_header X-Content-Type-Options "nosniff" always;
   add_header Referrer-Policy "strict-origin-when-cross-origin" always;

   client_max_body_size 10M;
   server_tokens off;

   location / {
       proxy_pass http://unix:$APP_DIR/gunicorn.sock;
       proxy_set_header Host \$host;
       proxy_set_header X-Real-IP \$remote_addr;
       proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
       proxy_set_header X-Forwarded-Proto \$scheme;
       proxy_redirect off;
   }
}
EOF
else
   echo "[*] Preparing baseline Nginx HTTP block for Certbot generation..."
   cat <<EOF > "/etc/nginx/sites-available/$DOMAIN"
server {
   listen 80;
   listen [::]:80;
   server_name $DOMAIN www.$DOMAIN;

   limit_req zone=general burst=20 nodelay;
   limit_conn addr 20;
   client_body_timeout 10s;
   client_header_timeout 10s;
   keepalive_timeout 15s;

   add_header X-Frame-Options "SAMEORIGIN" always;
   add_header X-XSS-Protection "1; mode=block" always;
   add_header X-Content-Type-Options "nosniff" always;
   add_header Referrer-Policy "strict-origin-when-cross-origin" always;

   client_max_body_size 10M;
   server_tokens off;

   location / {
       proxy_pass http://unix:$APP_DIR/gunicorn.sock;
       proxy_set_header Host \$host;
       proxy_set_header X-Real-IP \$remote_addr;
       proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
       proxy_set_header X-Forwarded-Proto \$scheme;
       proxy_redirect off;
   }
}
EOF
fi

ln -sf "/etc/nginx/sites-available/$DOMAIN" /etc/nginx/sites-enabled/
rm -f /etc/nginx/sites-enabled/default

if nginx -t; then
   systemctl restart nginx
else
   echo "[!] CRITICAL ERROR: Nginx configuration is invalid."
   exit 1
fi

# =======================
# SSL/TLS Provisioning
# =======================
if [ -n "$SSL_ZIP_PATH" ] && [ -f "$SSL_ZIP_PATH" ]; then
   echo "[*] Skipping Certbot. Custom Porkbun SSL certificates are deployed and active!"
else
   echo "[*] Installing Certbot and requesting Let's Encrypt SSL certificates..."
   snap install core; snap refresh core
   snap install --classic certbot
   ln -sf /snap/bin/certbot /usr/bin/certbot

   certbot --nginx -d "$DOMAIN" -d "www.$DOMAIN" --non-interactive --agree-tos -m "$ADMIN_EMAIL" || echo "[!] Certbot validation failed."
fi

echo "[*] Starting Application Server..."
systemctl enable --now "gunicorn-$DOMAIN.service"

echo "[*] ======================================================================"
echo "[*] Application Deployment Complete!"
echo "[*] ======================================================================"