#!/bin/bash

# Self-installing heartbeat for a RHEL 8 DTN node.
#
# Installs and enables the systemd service
#   mghpcc-annual-maint-dtn-proof-of-life
# which curls https://$HOST.$DOMAIN/ every 30 seconds so the proof-of-life
# monitor sees this host as alive. The service starts at boot and keeps
# running (Restart=always).
#
# Deploy: copy this script plus the site config to the DTN and run as root:
#   scp setup-dtn-heartbeat.sh local_settings/site.conf root@DTN:
#   ssh root@DTN 'bash setup-dtn-heartbeat.sh'

set -euo pipefail

# ---- site configuration ------------------------------------------------
# Instance settings live in local_settings/site.conf (see site.conf.example).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SITE_CONF="${SITE_CONF:-}"
if [ -z "$SITE_CONF" ]; then
    for candidate in "$SCRIPT_DIR/site.conf" \
                     "$SCRIPT_DIR/local_settings/site.conf" \
                     "$SCRIPT_DIR/../local_settings/site.conf"; do
        [ -f "$candidate" ] && SITE_CONF="$candidate" && break
    done
fi
if [ -z "$SITE_CONF" ] || [ ! -f "$SITE_CONF" ]; then
    echo "ERROR: site config not found." >&2
    echo "Copy local_settings/site.conf.example to site.conf next to this" >&2
    echo "script (or to ../local_settings/), or set SITE_CONF=/path/to/conf." >&2
    exit 1
fi
# shellcheck source=/dev/null
. "$SITE_CONF"
for var in HOST DOMAIN SERVER_IP; do
    if [ -z "${!var:-}" ]; then
        echo "ERROR: $var is not set in $SITE_CONF" >&2
        exit 1
    fi
done
FQDN="${HOST}.${DOMAIN}"

UNIT="mghpcc-annual-maint-dtn-proof-of-life.service"

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: this script must be run as root." >&2
    exit 1
fi

echo "====== 1. Writing /etc/systemd/system/$UNIT ======"
# Unquoted heredoc: $FQDN and $SERVER_IP are substituted now; the unit body
# intentionally contains no other dollar signs.
cat > "/etc/systemd/system/$UNIT" <<EOF
[Unit]
Description=MGHPCC annual maintenance DTN proof-of-life heartbeat (curl every 30s)
# Wait for a usable network at boot before the first heartbeat
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
# Heartbeat loop: a failed curl (server down, DNS outage during maintenance)
# must not stop the loop - that is exactly when the heartbeat matters most.
# --resolve pins the hostname to its known-fixed IP so the heartbeat works
# even with DNS down, while TLS SNI + certificate validation still use the
# real hostname (unlike curling the bare IP, which would fail validation).
ExecStart=/bin/bash -c 'while true; do curl -fsS -m 10 -o /dev/null --resolve ${FQDN}:443:${SERVER_IP} https://${FQDN}/ || true; sleep 30; done'
# Belt and braces: if the loop process dies for any reason, restart it
Restart=always
RestartSec=10
# No privileges needed to run curl
User=nobody
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "/etc/systemd/system/$UNIT"

echo "====== 2. Enabling (start at boot) and starting now ======"
systemctl daemon-reload
systemctl enable --now "$UNIT"

echo "====== 3. Status ======"
sleep 2
systemctl status --no-pager "$UNIT" || true

echo "=================================================="
echo " Heartbeat installed and running."
echo "   Watch it:  journalctl -u $UNIT -f"
echo "   Stop it:   systemctl disable --now $UNIT"
echo "=================================================="
