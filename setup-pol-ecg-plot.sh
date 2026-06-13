#!/bin/bash

# Self-installing ECG-style heartbeat plotter (Debian 12 web server).
#
# Installs:
#   /usr/local/bin/proof-of-life-ecg       - python3/matplotlib program that
#                                            renders a hospital-monitor style
#                                            image of proof-of-life queries
#   proof-of-life-ecg.service / .timer     - regenerates the image every 30s
#   /var/www/flaskapp/static/ecg.png       - output image, served by Flask at
#                                            https://<fqdn>/static/ecg.png
#
# Each query logged by the CSV logger (setup-pol-csv-logger.sh) is drawn as
# one heartbeat (QRS complex) on a black monitor screen, one channel per
# tracked IP. The healthy rhythm is one beat every 30 seconds; vertical
# gridlines mark 30s intervals so a healthy trace shows one beat per cell.
#
# This component is independent of the proof-of-life page checker and of the
# CSV logger's code: it only READS /etc/proof-of-life.conf and the CSVs in
# /var/lib/proof-of-life-csv/.
#
# Run as root.

set -euo pipefail

# ---- site configuration ------------------------------------------------
# Instance settings live in local_settings/site.conf (see site.conf.example).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SITE_CONF="${SITE_CONF:-}"
if [ -z "$SITE_CONF" ]; then
    for candidate in "$SCRIPT_DIR/local_settings/site.conf" "$SCRIPT_DIR/site.conf"; do
        [ -f "$candidate" ] && SITE_CONF="$candidate" && break
    done
fi
if [ -z "$SITE_CONF" ] || [ ! -f "$SITE_CONF" ]; then
    echo "ERROR: site config not found." >&2
    echo "Copy local_settings/site.conf.example to local_settings/site.conf," >&2
    echo "place site.conf next to this script, or set SITE_CONF=/path/to/conf." >&2
    exit 1
fi
# shellcheck source=/dev/null
. "$SITE_CONF"
for var in HOST DOMAIN; do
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

export DEBIAN_FRONTEND=noninteractive

echo "====== 1. Installing matplotlib (via apt, PEP 668 safe) ======"
apt-get update -y
apt-get install -y python3-matplotlib

echo "====== 2. Installing ECG plotter program ======"
cat > /usr/local/bin/proof-of-life-ecg <<'PYEOF'
#!/usr/bin/env python3
"""Render proof-of-life queries as a bedside-monitor style ECG image.

Each query (from the per-IP CSVs written by proof-of-life-csv-logger) is
drawn as one synthetic heartbeat. Healthy rhythm = one beat every 30 s.
"""
import argparse
import csv
import time
from datetime import datetime, timezone
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

CONFIG = Path("/etc/proof-of-life.conf")
DATA_DIR = Path("/var/lib/proof-of-life-csv")

HEALTHY_INTERVAL = 30.0   # seconds between beats when healthy
FLATLINE_AFTER = 90.0     # no beat for this long => flatline alarm

SCREEN_BG = "#000000"
TRACE_GREEN = "#00ff66"
GRID_GREEN = "#0c3320"
LABEL_AMBER = "#ffbf00"
ALARM_RED = "#ff3333"


def tracked_ips():
    ips = []
    for line in CONFIG.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            ips.append(line)
    return ips


def beats_for(ip, t_start, t_end):
    """Beat epochs for one IP inside [t_start, t_end], sorted."""
    path = DATA_DIR / f"{ip}.csv"
    beats = []
    if path.exists():
        with path.open() as f:
            for row in csv.DictReader(f):
                try:
                    epoch = int(row["epoch"])
                except (KeyError, ValueError):
                    continue
                if t_start <= epoch <= t_end:
                    beats.append(epoch)
    return sorted(beats)


def beat_wave(tau):
    """Synthetic PQRST heartbeat; tau = seconds relative to the R peak."""
    p = 0.12 * np.exp(-(((tau + 0.22) / 0.045) ** 2))
    q = -0.12 * np.exp(-(((tau + 0.04) / 0.012) ** 2))
    r = 1.00 * np.exp(-((tau / 0.016) ** 2))
    s = -0.22 * np.exp(-(((tau - 0.045) / 0.014) ** 2))
    t = 0.28 * np.exp(-(((tau - 0.32) / 0.090) ** 2))
    return p + q + r + s + t


def channel_trace(t_axis, beat_times_rel):
    trace = np.zeros_like(t_axis)
    for beat in beat_times_rel:
        trace += beat_wave(t_axis - beat)
    return trace


def style_axes(ax, window):
    ax.set_facecolor(SCREEN_BG)
    ax.set_xlim(-window, 0)
    ax.set_ylim(-0.5, 1.45)
    ax.set_yticks([])
    for spine in ax.spines.values():
        spine.set_visible(False)
    # ECG paper: a vertical line per healthy 30s interval
    for x in np.arange(0, -window - 1, -HEALTHY_INTERVAL):
        ax.axvline(x, color=GRID_GREEN, linewidth=0.8, zorder=0)
    ax.axhline(0, color=GRID_GREEN, linewidth=0.5, zorder=0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--window-minutes", type=float, default=10.0,
                        help="how far back to plot (default 10)")
    parser.add_argument("--output", default="/var/www/flaskapp/static/ecg.png",
                        help="output PNG path")
    args = parser.parse_args()

    window = args.window_minutes * 60.0
    now = time.time()
    ips = tracked_ips()
    if not ips:
        raise SystemExit("no tracked IPs in config")

    t_axis = np.arange(-window, 0, 0.04)

    fig, axes = plt.subplots(len(ips), 1, sharex=True,
                             figsize=(14, 2.2 * len(ips) + 0.8))
    if len(ips) == 1:
        axes = [axes]
    fig.patch.set_facecolor(SCREEN_BG)

    for ax, ip in zip(axes, ips):
        beats = beats_for(ip, now - window, now)
        beats_rel = [b - now for b in beats]
        style_axes(ax, window)
        ax.plot(t_axis, channel_trace(t_axis, beats_rel),
                color=TRACE_GREEN, linewidth=1.3)

        ax.text(0.01, 0.88, ip, transform=ax.transAxes,
                color=TRACE_GREEN, fontsize=12, family="monospace",
                weight="bold")

        last_age = (now - beats[-1]) if beats else None
        if last_age is None or last_age > FLATLINE_AFTER:
            status, color = "FLATLINE", ALARM_RED
        else:
            intervals = np.diff(beats[-10:])
            mean_iv = float(np.mean(intervals)) if len(intervals) else None
            status = (f"{mean_iv:.0f}s rhythm" if mean_iv
                      else "first beat")
            color = (TRACE_GREEN if mean_iv and mean_iv <= 1.5 * HEALTHY_INTERVAL
                     else LABEL_AMBER)
        ax.text(0.99, 0.88, status, transform=ax.transAxes,
                color=color, fontsize=13, family="monospace",
                weight="bold", ha="right")

    bottom = axes[-1]
    ticks = np.arange(0, -window - 1, -60)
    bottom.set_xticks(ticks)
    bottom.set_xticklabels([f"-{abs(t) / 60:.0f}m" if t else "now"
                            for t in ticks],
                           color=TRACE_GREEN, family="monospace")
    bottom.tick_params(colors=TRACE_GREEN)

    stamp = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    fig.suptitle(
        f"PROOF OF LIFE MONITOR   {stamp}   healthy rhythm: 1 beat / 30s",
        color=LABEL_AMBER, fontsize=13, family="monospace")

    fig.tight_layout(rect=(0, 0, 1, 0.95))
    out = Path(args.output)
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix(".tmp.png")
    fig.savefig(tmp, dpi=110, facecolor=SCREEN_BG)
    tmp.replace(out)  # atomic: never serve a half-written image


if __name__ == "__main__":
    main()
PYEOF
chmod 755 /usr/local/bin/proof-of-life-ecg

echo "====== 3. Installing systemd service and timer ======"
cat > /etc/systemd/system/proof-of-life-ecg.service <<'EOF'
[Unit]
Description=Render proof-of-life ECG monitor image

[Service]
Type=oneshot
ExecStart=/usr/local/bin/proof-of-life-ecg
EOF

cat > /etc/systemd/system/proof-of-life-ecg.timer <<'EOF'
[Unit]
Description=Re-render proof-of-life ECG image every 30 seconds

[Timer]
OnBootSec=45s
OnUnitActiveSec=30s
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now proof-of-life-ecg.timer

echo "====== 4. First render ======"
/usr/local/bin/proof-of-life-ecg
ls -l /var/www/flaskapp/static/ecg.png

echo "=================================================="
echo " ECG monitor active."
echo "   Image:    https://$FQDN/static/ecg.png"
echo "   Render:   /usr/local/bin/proof-of-life-ecg [--window-minutes N]"
echo "   Timer:    systemctl list-timers proof-of-life-ecg.timer"
echo "=================================================="
