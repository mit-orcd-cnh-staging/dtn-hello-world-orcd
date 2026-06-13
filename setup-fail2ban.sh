#!/bin/bash

# Install and configure fail2ban on Debian 12 to protect:
#   - SSH        (sshd jail, reading the systemd journal)
#   - HTTP/HTTPS (standard nginx jails, reading nginx's log files)
#
# Configuration is written to /etc/fail2ban/jail.local, the standard local
# override file that survives fail2ban package upgrades.
#
# Run as root (the system this targets is administered as root).

set -euo pipefail

# ---- site configuration (optional for this installer) -------------------
# If a site.conf is present and sets IGNORE_IP, that IP/CIDR is added to
# fail2ban's ignoreip so the admin can't lock themselves out.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SITE_CONF="${SITE_CONF:-}"
if [ -z "$SITE_CONF" ]; then
    for candidate in "$SCRIPT_DIR/local_settings/site.conf" "$SCRIPT_DIR/site.conf"; do
        [ -f "$candidate" ] && SITE_CONF="$candidate" && break
    done
fi
if [ -n "$SITE_CONF" ] && [ -f "$SITE_CONF" ]; then
    # shellcheck source=/dev/null
    . "$SITE_CONF"
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: this script must be run as root." >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "====== 1. Installing fail2ban and nftables ======"
apt-get update -y
# nftables is the default Debian 12 firewall backend; fail2ban uses it to
# insert ban rules. python3-systemd lets fail2ban read the systemd journal.
apt-get install -y fail2ban nftables python3-systemd

echo "====== 2. Writing /etc/fail2ban/jail.local ======"
cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
# Never ban localhost. Add your own trusted IPs/CIDRs to this line to avoid
# locking yourself out, e.g.: ignoreip = 127.0.0.1/8 ::1 203.0.113.0/24
ignoreip = 127.0.0.1/8 ::1

# Ban for 1 hour after maxretry failures within a 10 minute window
bantime  = 1h
findtime = 10m
maxretry = 5

# Repeat offenders get exponentially longer bans, up to 1 week
bantime.increment = true
bantime.factor    = 2
bantime.maxtime   = 1w

# Apply bans with nftables (Debian 12's native firewall)
banaction          = nftables-multiport
banaction_allports = nftables-allports

# ------------------------------------------------------------------
# SSH
# ------------------------------------------------------------------
[sshd]
enabled = true
port    = ssh
# Debian 12 cloud images have no rsyslog, so /var/log/auth.log does not
# exist; read sshd's authentication failures from the systemd journal.
backend = systemd
# "aggressive" also catches pre-auth probes and banner scans
mode    = aggressive

# ------------------------------------------------------------------
# Nginx (HTTP and HTTPS - bans apply to both ports)
# ------------------------------------------------------------------

# Repeated HTTP basic-auth failures
[nginx-http-auth]
enabled = true
port    = http,https
logpath = /var/log/nginx/error.log

# Clients sending malformed/garbage requests (typically scanners)
[nginx-bad-request]
enabled = true
port    = http,https
logpath = /var/log/nginx/access.log

# Bots probing for known-vulnerable paths (phpmyadmin, .env, etc.)
[nginx-botsearch]
enabled  = true
port     = http,https
logpath  = /var/log/nginx/access.log
maxretry = 2
EOF

# Optional: keep the admin's address out of the ban lists (from site.conf)
if [ -n "${IGNORE_IP:-}" ]; then
    sed -i "s|^ignoreip = .*|& ${IGNORE_IP}|" /etc/fail2ban/jail.local
    echo "Added ${IGNORE_IP} to ignoreip"
fi

echo "====== 3. Enabling and starting services ======"
systemctl enable --now nftables
systemctl enable fail2ban
systemctl restart fail2ban

echo "====== 4. Verifying ======"
# Give fail2ban a moment to bring up all jails
sleep 3
fail2ban-client status
echo
fail2ban-client status sshd

echo "=================================================="
echo " fail2ban is active."
echo "   Check a jail:   fail2ban-client status nginx-botsearch"
echo "   Unban an IP:    fail2ban-client set sshd unbanip <IP>"
echo "   Watch activity: journalctl -u fail2ban -f"
echo "=================================================="
