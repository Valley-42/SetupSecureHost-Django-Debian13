#!/bin/bash
# ==============================================================================
# system_setup: Debian 13 Server Hardening & Infrastructure Provisioning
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

# Configuration variables (modify these as needed)
ADMIN_EMAIL="admin@host.com"
SSH_PORT=2222
TIMEZONE="Europe/Helsinki"

clear
echo "=============================================================="
echo " Debian 13 Server Hardening Script"
echo "=============================================================="
echo ""
echo "The following actions will be performed:"
echo "  - Install essential packages (ufw, fail2ban, nginx, etc.)"
echo "  - Harden kernel network parameters"
echo "  - Secure /dev/shm shared memory"
echo "  - Harden SSH configuration and change port to $SSH_PORT"
echo "  - Configure UFW firewall (only $SSH_PORT, 80, 443 allowed)"
echo "  - Enable Fail2ban with UFW integration"
echo "  - Enable unattended security upgrades with reboot at 02:00"
echo "  - Email reports to: $ADMIN_EMAIL"
echo "  - Timezone: $TIMEZONE"
echo ""
echo "Make sure you have:"
echo "  - A public SSH key ready (will be prompted)"
echo "  - Physical or out-of-band console access in case of lockout"
echo ""
echo "=============================================================="
read -r -p "Type 'y' or 'yes' to proceed, anything else to abort: " confirm
case "$confirm" in
   [yY]|[yY][eE][sS])
       echo "[*] Proceeding with hardening..."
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
# System Updates & Timezone
# =======================
echo "[*] Updating system packages and setting timezone..."
apt-get update && apt-get upgrade -y
timedatectl set-timezone "$TIMEZONE"

# =======================
# Package Installation
# =======================
echo "[*] Installing required architectural packages..."
apt-get install -y ufw fail2ban nginx python3-venv python3-dev python3-pip \
   curl wget git unattended-upgrades apt-listchanges snapd acl sudo unzip bsd-mailx

# =======================
# Kernel Parameter Hardening (sysctl)
# =======================
echo "[*] Hardening kernel network parameters..."
cat <<EOF > /etc/sysctl.d/99-security-hardening.conf
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv4.conf.all.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.ip_forward = 0
net.ipv6.conf.all.forwarding = 0
fs.suid_dumpable = 0
kernel.randomize_va_space = 2
EOF
sysctl --system

# =======================
# Shared Memory Restraints (/dev/shm)
# =======================
echo "[*] Securing /dev/shm shared memory..."
cp /etc/fstab /etc/fstab.bak
if ! grep -q "/dev/shm" /etc/fstab; then
   echo "tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=256M 0 0" >> /etc/fstab
else
   sed -i 's|.*tmpfs.*/dev/shm.*|tmpfs /dev/shm tmpfs defaults,noexec,nodev,nosuid,size=256M 0 0|g' /etc/fstab
fi

if findmnt --verify --verbose; then
   systemctl daemon-reload
   if mountpoint -q /dev/shm; then
      mount -o remount /dev/shm
   fi
else
   echo "[!] CRITICAL ERROR: fstab validation failed. Restoring backup..."
   mv /etc/fstab.bak /etc/fstab
   exit 1
fi

# =======================
# SSH Key Setup & Hardening (Debian 13 Socket Activation)
# =======================
echo "[*] Hardening SSH configuration..."
echo ""
echo "---------------------------------------------------------------"
echo "ACTION REQUIRED: To prevent lockout, you must provide a public SSH key."
while true; do
   read -r -p "Paste your public SSH key (e.g., ssh-ed25519 AAA...): " USER_SSH_KEY
   if [ -n "$USER_SSH_KEY" ]; then
       break
   else
       echo "[!] SSH key cannot be empty. Please try again."
   fi
done
echo "---------------------------------------------------------------"

mkdir -p /root/.ssh
chmod 700 /root/.ssh
echo "$USER_SSH_KEY" > /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys

cp /etc/ssh/sshd_config /etc/ssh/sshd_config.bak
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#*X11Forwarding.*/X11Forwarding no/' /etc/ssh/sshd_config
sed -i 's/^#*AllowTcpForwarding.*/AllowTcpForwarding no/' /etc/ssh/sshd_config
sed -i 's/^#*MaxAuthTries.*/MaxAuthTries 3/' /etc/ssh/sshd_config

if sshd -t; then
   echo "[*] SSH configuration syntax OK."
else
   echo "[!] CRITICAL ERROR: SSH configuration syntax is invalid. Restoring backup..."
   mv /etc/ssh/sshd_config.bak /etc/ssh/sshd_config
   exit 1
fi

echo "[*] Preparing SSH Socket drop-in for port $SSH_PORT (will activate at end of script)..."
mkdir -p /etc/systemd/system/ssh.socket.d
cat <<EOF > /etc/systemd/system/ssh.socket.d/listen.conf
[Socket]
ListenStream=
ListenStream=$SSH_PORT
EOF
systemctl daemon-reload

# =======================
# Uncomplicated Firewall (UFW)
# =======================
echo "[*] Configuring UFW default-deny firewall..."
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow "$SSH_PORT"/tcp comment 'Custom SSH Port'
ufw allow 80/tcp comment 'HTTP for Certbot/Web'
ufw allow 443/tcp comment 'HTTPS for Web'
ufw --force enable

# =======================
# Adaptive Intrusion Prevention (Fail2ban)
# =======================
echo "[*] Configuring Fail2ban..."
cat <<EOF > /etc/fail2ban/jail.local
[DEFAULT]
banaction = ufw
banaction_allports = ufw
backend = systemd
findtime  = 10m
maxretry  = 5
bantime   = 1h

[sshd]
enabled = true
port    = $SSH_PORT
maxretry = 3
EOF
systemctl enable --now fail2ban
systemctl restart fail2ban

# =======================
# Nightly Auto-Updates (Unattended Upgrades)
# =======================
RELEASE=$(lsb_release -cs)
echo "[*] Configuring Unattended Upgrades for autonomous patching..."
cat <<EOF > /etc/apt/apt.conf.d/50unattended-upgrades
Unattended-Upgrade::Origins-Pattern {
   "origin=Debian,codename=${RELEASE}-security,label=Debian-Security";
};
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "02:00";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Mail "$ADMIN_EMAIL";
EOF

cat <<EOF > /etc/apt/apt.conf.d/20auto-upgrades
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF
systemctl restart unattended-upgrades

echo "[*] ======================================================================"
echo "[*] Server hardening is complete. All services are configured."
echo "[*] ======================================================================"
echo ""
echo "[!] IMPORTANT: SSH port change has been PREPARED but NOT yet activated."
echo "    Your current session on port 22 is still active."
echo ""
echo "    Before proceeding, open a SECOND terminal and be ready to connect:"
echo "      ssh -p $SSH_PORT root@<your-server-ip>"
echo ""
echo "    After activation, port 22 will be CLOSED. Only port $SSH_PORT will work."
echo ""
read -r -p "Activate SSH on port $SSH_PORT now? (y/n): " activate_ssh
case "$activate_ssh" in
    [yY]|[yY][eE][sS])
        echo "[*] Stopping ssh.service to release the socket..."
        systemctl stop ssh.service 2>/dev/null || true

        if systemctl restart ssh.socket 2>/dev/null; then
            echo "[*] SSH socket now listening on port $SSH_PORT (socket activation)"
        else
            echo "[!] Socket activation failed. Falling back to sshd_config..."
            rm -f /etc/systemd/system/ssh.socket.d/listen.conf
            systemctl daemon-reload

            systemctl mask ssh.socket --quiet
            systemctl stop ssh.socket --quiet 2>/dev/null || true

            if grep -q '^Port ' /etc/ssh/sshd_config; then
                sed -i "s/^Port .*/Port $SSH_PORT/" /etc/ssh/sshd_config
            else
                echo "Port $SSH_PORT" >> /etc/ssh/sshd_config
            fi

            systemctl enable --now ssh.service
            echo "[*] SSH now listening on port $SSH_PORT (sshd_config fallback)"
        fi
        ;;
    *)
        echo "[*] SSH port change SKIPPED. The drop-in is saved and will take effect"
        echo "    on next reboot, or you can activate manually with:"
        echo "      systemctl stop ssh.service && systemctl restart ssh.socket"
        ;;
esac

echo ""
echo "[*] ======================================================================"
echo "[*] Done! You are now ready to run the Application Deployment script."
echo "[*]   -> bash app_setup.sh"
echo "[*] ======================================================================"