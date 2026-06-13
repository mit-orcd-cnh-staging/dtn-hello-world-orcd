#!/bin/bash

# Install the mghpcc-annual-maint-dtn-proof-of-life heartbeat service on a
# RHEL 8 system by rendering the unit template with values from the site
# config. The service curls https://$HOST.$DOMAIN/ every 30 seconds so the
# proof-of-life monitor sees this host as alive.
#
# Run as root with the template and a site.conf next to this script (or use
# ../local_settings/site.conf when run from the repo).
#
# NOTE: setup-dtn-heartbeat.sh is the preferred single-file deliverable;
# this thin installer + template pair is kept for reference and for fleets
# that template units some other way.

set -euo pipefail

UNIT="mghpcc-annual-maint-dtn-proof-of-life.service"
TEMPLATE="$UNIT.template"

# ---- site configuration ------------------------------------------------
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

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: this script must be run as root." >&2
    exit 1
fi

if [ ! -f "$SCRIPT_DIR/$TEMPLATE" ]; then
    echo "ERROR: $TEMPLATE not found next to this script." >&2
    exit 1
fi

echo "====== Rendering and installing $UNIT ======"
sed -e "s|@FQDN@|$FQDN|g" -e "s|@SERVER_IP@|$SERVER_IP|g" \
    "$SCRIPT_DIR/$TEMPLATE" > "/etc/systemd/system/$UNIT"
chmod 644 "/etc/systemd/system/$UNIT"
systemctl daemon-reload

echo "====== Enabling (start at boot) and starting now ======"
systemctl enable --now "$UNIT"

echo "====== Status ======"
sleep 2
systemctl status --no-pager "$UNIT" || true

echo "=================================================="
echo " Heartbeat installed and running."
echo "   Watch it:  journalctl -u $UNIT -f"
echo "   Stop it:   systemctl disable --now $UNIT"
echo "=================================================="
