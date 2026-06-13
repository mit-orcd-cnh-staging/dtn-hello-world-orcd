#!/bin/bash

# Self-installing CSV logger for proof-of-life queries (Debian 12 web server).
#
# Installs:
#   /usr/local/sbin/proof-of-life-csv-logger   - python3, appends every request
#                                                from each tracked IP to a CSV
#   /var/lib/proof-of-life-csv/<ip>.csv        - one CSV per tracked IP
#   proof-of-life-csv.service / .timer         - runs the logger every 30s
#
# Tracked IPs come from the existing /etc/proof-of-life.conf (one per line).
# This component is intentionally independent of the proof-of-life page
# checker: separate script, separate state, separate systemd units. It shares
# only the config file. The ECG plotter (setup-pol-ecg-plot.sh) reads the
# CSVs this logger produces.
#
# Duplicate protection (added after a real incident where a run lost sight of
# its state and re-appended the full history with a second header):
#   - an exclusive flock serializes concurrent runs (timer + manual)
#   - each CSV's own last epoch is the dedupe authority: only strictly newer
#     entries are ever appended, so even a full log re-read cannot duplicate
#   - state.json is written atomically (tmp + rename) and read tolerantly
#
# Run as root.

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: this script must be run as root." >&2
    exit 1
fi

echo "====== 1. Installing logger program ======"
cat > /usr/local/sbin/proof-of-life-csv-logger <<'PYEOF'
#!/usr/bin/env python3
"""Append every tracked-IP request in the nginx access log to per-IP CSVs.

Normally reads only the log bytes added since the previous run (offset +
inode kept in state.json). Robustness guarantees, in order of authority:

1. An exclusive flock on the data directory serializes concurrent runs.
2. Each CSV's last epoch is the dedupe boundary: only entries strictly
   newer than it are appended. Losing or corrupting state.json therefore
   costs a harmless full re-read, never duplicate rows.
3. state.json is replaced atomically and read tolerantly.
"""
import csv
import fcntl
import json
import os
import re
from datetime import datetime, timezone
from pathlib import Path

CONFIG = Path("/etc/proof-of-life.conf")
ACCESS_LOG = Path("/var/log/nginx/access.log")
ROTATED_LOG = Path("/var/log/nginx/access.log.1")
DATA_DIR = Path("/var/lib/proof-of-life-csv")
STATE_FILE = DATA_DIR / "state.json"
LOCK_FILE = DATA_DIR / ".lock"

TIMESTAMP_RE = re.compile(r"\[([^\]]+)\]")


def tracked_ips():
    ips = set()
    for line in CONFIG.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            ips.add(line)
    return ips


def parse_line(line, ips):
    """Return (ip, datetime) if the line is a request from a tracked IP."""
    fields = line.split(None, 1)
    if not fields or fields[0] not in ips:
        return None
    match = TIMESTAMP_RE.search(line)
    if not match:
        return None
    try:
        stamp = datetime.strptime(match.group(1), "%d/%b/%Y:%H:%M:%S %z")
    except ValueError:
        return None
    return fields[0], stamp


def load_state():
    try:
        raw = json.loads(STATE_FILE.read_text())
        return {"inode": raw.get("inode"), "offset": int(raw.get("offset", 0))}
    except (FileNotFoundError, ValueError, TypeError, AttributeError):
        # Missing or corrupt state: fall back to a full log read. The
        # per-CSV dedupe in append_rows() makes this safe.
        return {"inode": None, "offset": 0}


def save_state(state):
    tmp = STATE_FILE.with_name("state.json.tmp")
    tmp.write_text(json.dumps(state))
    os.replace(tmp, STATE_FILE)


def read_new_lines():
    """Return log lines added since the last run, handling rotation."""
    state = load_state()

    try:
        current = ACCESS_LOG.stat()
    except FileNotFoundError:
        return [], state

    lines = []
    if state["inode"] is not None and current.st_ino != state["inode"]:
        # access.log was rotated since last run; drain the tail of the old
        # file (now access.log.1) before starting on the new one
        try:
            if ROTATED_LOG.stat().st_ino == state["inode"]:
                with ROTATED_LOG.open() as f:
                    f.seek(state["offset"])
                    lines.extend(f.readlines())
        except FileNotFoundError:
            pass
        state = {"inode": current.st_ino, "offset": 0}

    if state["inode"] is None:
        state = {"inode": current.st_ino, "offset": 0}

    # Guard against in-place truncation (e.g. copytruncate rotation)
    if state["offset"] > current.st_size:
        state["offset"] = 0

    with ACCESS_LOG.open() as f:
        f.seek(state["offset"])
        lines.extend(f.readlines())
        state["offset"] = f.tell()
    state["inode"] = current.st_ino
    return lines, state


def last_logged_epoch(csv_path):
    """Epoch of the newest row already in the CSV (0 if none)."""
    try:
        with csv_path.open("rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - 4096))
            tail = f.read().decode(errors="replace").splitlines()
    except FileNotFoundError:
        return 0
    for line in reversed(tail):
        first = line.split(",", 1)[0].strip()
        if first.isdigit():
            return int(first)
    return 0


def append_rows(ip, stamps):
    csv_path = DATA_DIR / f"{ip}.csv"
    last = last_logged_epoch(csv_path)
    # The CSV itself is the dedupe authority: append only strictly newer
    # entries. (Boundary case: a second query in the same second as the
    # last recorded row would be dropped; at a 30s heartbeat cadence and
    # 1s log resolution this is acceptable.)
    new = [s.astimezone(timezone.utc) for s in sorted(stamps)
           if int(s.timestamp()) > last]
    if not new:
        return
    needs_header = (not csv_path.exists()) or csv_path.stat().st_size == 0
    with csv_path.open("a", newline="") as f:
        writer = csv.writer(f)
        if needs_header:
            writer.writerow(["epoch", "utc_time"])
        for utc in new:
            writer.writerow([int(utc.timestamp()),
                             utc.strftime("%Y-%m-%dT%H:%M:%SZ")])


def main():
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    with LOCK_FILE.open("w") as lock:
        # Serialize with any concurrently started run (timer vs manual)
        fcntl.flock(lock, fcntl.LOCK_EX)

        ips = tracked_ips()
        lines, state = read_new_lines()

        hits = {}
        for line in lines:
            parsed = parse_line(line, ips)
            if parsed:
                hits.setdefault(parsed[0], []).append(parsed[1])

        for ip, stamps in hits.items():
            append_rows(ip, stamps)

        save_state(state)


if __name__ == "__main__":
    main()
PYEOF
chmod 755 /usr/local/sbin/proof-of-life-csv-logger

echo "====== 2. Installing systemd service and timer ======"
cat > /etc/systemd/system/proof-of-life-csv.service <<'EOF'
[Unit]
Description=Log proof-of-life queries from nginx access log to per-IP CSVs

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/proof-of-life-csv-logger
EOF

cat > /etc/systemd/system/proof-of-life-csv.timer <<'EOF'
[Unit]
Description=Run proof-of-life CSV logger every 30 seconds

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
# Default timer accuracy is 1 minute, too coarse for a 30s cadence
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload

echo "====== 3. First run, then enable timer ======"
# Run once BEFORE starting the timer so there is no concurrent "first run"
# (the flock makes overlap harmless anyway, but ordering keeps it simple).
/usr/local/sbin/proof-of-life-csv-logger
systemctl enable --now proof-of-life-csv.timer
ls -l /var/lib/proof-of-life-csv/ || true

echo "=================================================="
echo " CSV logger active."
echo "   CSVs:        /var/lib/proof-of-life-csv/<ip>.csv"
echo "   Run now:     /usr/local/sbin/proof-of-life-csv-logger"
echo "   Timer:       systemctl list-timers proof-of-life-csv.timer"
echo "=================================================="
