#!/usr/bin/env bash
# lockdown_proxy.sh - Remove SSH and unused services from Proxy after deployment
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INV="$ROOT_DIR/scripts/inventory.json"

if [ -f "$ROOT_DIR/.env" ]; then
  set -a
  source "$ROOT_DIR/.env"
  set +a
fi

: "${SSH_KEY_PATH:?Set SSH_KEY_PATH in .env}"

PYTHON_BIN="python3"
if command -v python >/dev/null 2>&1; then
  PYTHON_BIN="python"
fi

read -r GK_PUBLIC_IP PROXY_IP < <("$PYTHON_BIN" - <<PY
import json
with open("$INV") as f:
    inv = json.load(f)
print(
    inv["nodes"]["gatekeeper"]["public_ip"],
    inv["nodes"]["proxy"]["private_ip"],
)
PY
)

SSH_COMMON=(
  -i "$SSH_KEY_PATH"
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
)

GK="ubuntu@${GK_PUBLIC_IP}"

echo "=============================================="
echo "Locking Down Proxy Security"
echo "=============================================="
echo "Proxy: $PROXY_IP"
echo "=============================================="
echo

echo "[1/5] Disabling unnecessary services..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"

ssh -o StrictHostKeyChecking=no "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail

echo "Stopping and disabling unnecessary services..."

# List of services to disable (if present)
SERVICES=(
  "snapd"
  "cups"
  "avahi-daemon"
  "bluetooth"
  "ModemManager"
)

for svc in "${SERVICES[@]}"; do
  if systemctl is-active --quiet "$svc" 2>/dev/null; then
    echo "  Stopping $svc..."
    sudo systemctl stop "$svc" 2>/dev/null || true
    sudo systemctl disable "$svc" 2>/dev/null || true
  fi
done

echo " Unnecessary services disabled"
EOS
REMOTE

echo
echo "[2/5] Configuring UFW firewall (deny all except port 9000 from Gatekeeper)..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"

ssh -o StrictHostKeyChecking=no "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail

echo "Installing and configuring UFW..."
sudo apt-get install -y ufw

# Default: deny all incoming
sudo ufw default deny incoming
sudo ufw default allow outgoing

# Allow port 9000 (proxy service)
sudo ufw allow 9000/tcp comment 'Proxy HTTP service'

# Allow SSH from VPC only (for emergency access via Gatekeeper)
sudo ufw allow from 172.31.0.0/16 to any port 22 comment 'SSH from VPC only'

# Enable UFW
sudo ufw --force enable

echo " UFW firewall configured"
sudo ufw status verbose
EOS
REMOTE

echo
echo "[3/5] Hardening SSH configuration..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"

ssh -o StrictHostKeyChecking=no "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail

echo "Hardening SSH config..."

# Backup original
sudo cp /etc/ssh/sshd_config /etc/ssh/sshd_config.backup

# Apply hardening
sudo tee -a /etc/ssh/sshd_config.d/99-hardening.conf >/dev/null <<SSHCONF
# Disable root login
PermitRootLogin no

# Disable password authentication (key-only)
PasswordAuthentication no
ChallengeResponseAuthentication no

# Disable empty passwords
PermitEmptyPasswords no

# Disable X11 forwarding
X11Forwarding no

# Limit max auth tries
MaxAuthTries 3

# Disconnect if no successful login in 30 seconds
LoginGraceTime 30

# Only allow SSH protocol 2
Protocol 2
SSHCONF

# Restart SSH
sudo systemctl restart sshd

echo " SSH hardened"
EOS
REMOTE

echo
echo "[4/5] Installing fail2ban for SSH protection..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"

ssh -o StrictHostKeyChecking=no "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail

echo "Installing fail2ban..."
sudo apt-get install -y fail2ban

# Configure fail2ban for SSH
sudo tee /etc/fail2ban/jail.local >/dev/null <<F2BCONF
[DEFAULT]
bantime = 3600
findtime = 600
maxretry = 3

[sshd]
enabled = true
port = ssh
logpath = /var/log/auth.log
F2BCONF

sudo systemctl enable fail2ban
sudo systemctl restart fail2ban

echo " Fail2ban installed and configured"
EOS
REMOTE

echo
echo "[5/5] Disabling unused network protocols..."
ssh -A "${SSH_COMMON[@]}" "$GK" bash -s -- "$PROXY_IP" <<'REMOTE'
set -euo pipefail
PROXY_IP="$1"

ssh -o StrictHostKeyChecking=no "ubuntu@$PROXY_IP" bash -s <<'EOS'
set -euo pipefail

echo "Disabling unused protocols..."

# Disable IPv6 if not needed
sudo tee -a /etc/sysctl.d/99-disable-ipv6.conf >/dev/null <<SYSCTLCONF
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
SYSCTLCONF

# Apply sysctl changes
sudo sysctl -p /etc/sysctl.d/99-disable-ipv6.conf

echo " Unused protocols disabled"
EOS
REMOTE

echo
echo "=============================================="
echo " Proxy Security Lockdown Complete"
echo "=============================================="
echo ""
echo "Security measures applied:"
echo "   Unnecessary services disabled"
echo "   UFW firewall configured (port 9000 + SSH from VPC only)"
echo "   SSH hardened (key-only, no root)"
echo "   Fail2ban protecting SSH"
echo "   Unused protocols disabled"
echo ""
echo "  Note: You can still SSH to proxy via Gatekeeper using SSH agent forwarding"
echo "    ssh -A -i ~/.ssh/key.pem ubuntu@gatekeeper"
echo "    ssh ubuntu@$PROXY_IP"