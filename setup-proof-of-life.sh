#!/bin/bash

# Set up "proof of life" monitoring on the Flask/Nginx server (Debian 12).
#
# Installs:
#   /etc/proof-of-life.conf              - simple config: one tracked IP per line
#   /usr/local/sbin/proof-of-life-check  - finds each IP's last hit in the nginx logs
#   proof-of-life.service / .timer       - runs the check every minute
#   /var/www/flaskapp/app.py             - updated default page showing, per IP:
#                                          "last proof of life from <IP> : <date> and <time>"
#
# The checker writes its results to /var/www/flaskapp/proof_of_life.txt and the
# Flask page reads that file on every request, so the page updates without
# restarting Gunicorn. Last sightings are also kept in /var/lib/proof-of-life
# so they survive nginx log rotation.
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
for var in DTN_IP APP_DIR; do
    if [ -z "${!var:-}" ]; then
        echo "ERROR: $var is not set in $SITE_CONF" >&2
        exit 1
    fi
done

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: this script must be run as root." >&2
    exit 1
fi

CONFIG="/etc/proof-of-life.conf"

echo "====== 1. Writing config file (tracked IPs) ======"
# Do not clobber an existing config on re-run
if [ ! -f "$CONFIG" ]; then
    cat > "$CONFIG" <<EOF
# proof-of-life tracked IPs - one per line.
# Lines starting with # and blank lines are ignored.
$DTN_IP
EOF
    echo "Created $CONFIG"
else
    echo "$CONFIG already exists, leaving it unchanged"
fi

echo "====== 2. Installing checker script ======"
cat > /usr/local/sbin/proof-of-life-check <<'EOF'
#!/bin/bash
# For each IP in /etc/proof-of-life.conf, find its most recent request in the
# nginx access logs and record it. Results go to the Flask app's status file.
set -euo pipefail

CONFIG="/etc/proof-of-life.conf"
STATE_DIR="/var/lib/proof-of-life"
STATUS_FILE="/var/www/flaskapp/proof_of_life.txt"
# Check the rotated log too, oldest first, so the newest match wins
LOGS=("/var/log/nginx/access.log.1" "/var/log/nginx/access.log")

mkdir -p "$STATE_DIR"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

while IFS= read -r ip; do
    # Skip blank lines and comments
    [[ -z "$ip" || "$ip" == \#* ]] && continue

    # Newest log line from this IP across the log files
    line=""
    for log in "${LOGS[@]}"; do
        [ -f "$log" ] || continue
        match="$(awk -v ip="$ip" '$1 == ip' "$log" | tail -n 1)"
        [ -n "$match" ] && line="$match"
    done

    # Convert nginx timestamp [12/Jun/2026:18:49:06 +0000] to epoch seconds
    epoch=""
    if [ -n "$line" ]; then
        ts="$(sed -E 's/.*\[([^]]+)\].*/\1/' <<< "$line")"   # 12/Jun/2026:18:49:06 +0000
        dmy="${ts%%:*}"                                       # 12/Jun/2026
        rest="${ts#*:}"                                       # 18:49:06 +0000
        epoch="$(date -d "${dmy//\// } ${rest}" +%s 2>/dev/null || true)"
    fi

    # Keep the newest sighting ever seen, so log rotation can't lose it
    state_file="$STATE_DIR/$ip"
    prev="$(cat "$state_file" 2>/dev/null || echo 0)"
    if [ -n "$epoch" ] && [ "$epoch" -gt "$prev" ]; then
        echo "$epoch" > "$state_file"
        prev="$epoch"
    fi

    if [ "$prev" -gt 0 ]; then
        when_date="$(date -u -d "@$prev" '+%Y-%m-%d')"
        when_time="$(date -u -d "@$prev" '+%H:%M:%S UTC')"
        echo "$ip|$when_date|$when_time|$prev" >> "$tmp"
    else
        echo "$ip|never||" >> "$tmp"
    fi
done < "$CONFIG"

# Atomic update so the Flask app never reads a half-written file
mv "$tmp" "$STATUS_FILE"
chmod 644 "$STATUS_FILE"
trap - EXIT
EOF
chmod 755 /usr/local/sbin/proof-of-life-check

echo "====== 3. Updating Flask default page ======"
cat > "$APP_DIR/app.py" <<'EOF'
from datetime import datetime, timezone
from pathlib import Path

from flask import Flask

app = Flask(__name__)
STATUS_FILE = Path(__file__).resolve().parent / "proof_of_life.txt"
REFRESH_SECONDS = 30

PAGE = """<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>Proof of Life Monitor</title>
<style>
  body {{ font-family: sans-serif; margin: 2em; }}
  .meta {{ color: #555; }}
</style>
</head>
<body>
<h1>Proof of Life Monitor</h1>
{lines}
<p class="meta">last updated : {updated}</p>
<p class="meta">next update in <span id="countdown">{refresh}</span> seconds</p>
<script>
var remaining = {refresh};
var loadedAt = Date.now();

function formatAge(total) {{
    function pad(n) {{ return String(n).padStart(2, '0'); }}
    var days = Math.floor(total / 86400);
    var hours = Math.floor(total % 86400 / 3600);
    var mins = Math.floor(total % 3600 / 60);
    var secs = total % 60;
    return pad(days) + ':' + pad(hours) + ':' + pad(mins) + ':' + pad(secs);
}}

setInterval(function () {{
    var elapsed = Math.floor((Date.now() - loadedAt) / 1000);
    document.querySelectorAll('.age').forEach(function (el) {{
        el.textContent = formatAge(parseInt(el.dataset.age, 10) + elapsed);
    }});
    remaining -= 1;
    if (remaining <= 0) {{
        location.reload();
    }} else {{
        document.getElementById('countdown').textContent = remaining;
    }}
}}, 1000);
</script>
</body>
</html>"""


def format_age(seconds):
    """Format an elapsed time in seconds as DD:HH:MM:SS."""
    seconds = max(0, int(seconds))
    days, rem = divmod(seconds, 86400)
    hours, rem = divmod(rem, 3600)
    minutes, secs = divmod(rem, 60)
    return f'{days:02d}:{hours:02d}:{minutes:02d}:{secs:02d}'


@app.route('/')
def index():
    now = datetime.now(timezone.utc)
    lines = []
    try:
        for raw in STATUS_FILE.read_text().splitlines():
            ip, date, time, epoch = (raw.split('|') + ['', '', ''])[:4]
            if date == 'never':
                lines.append(f'<p>last proof of life from {ip} : never seen</p>')
            else:
                age_seconds = max(0, int(now.timestamp() - int(epoch)))
                lines.append(
                    f'<p>last proof of life from {ip} : {date} and {time} '
                    f'( time since last message : '
                    f'<span class="age" data-age="{age_seconds}">'
                    f'{format_age(age_seconds)}</span> )</p>'
                )
    except FileNotFoundError:
        lines.append('<p>proof-of-life monitor has not run yet</p>')

    updated = now.strftime('%Y-%m-%d %H:%M:%S UTC')
    return PAGE.format(
        lines='\n'.join(lines),
        updated=updated,
        refresh=REFRESH_SECONDS,
    )
EOF

echo "====== 4. Installing systemd service and timer ======"
cat > /etc/systemd/system/proof-of-life.service <<'EOF'
[Unit]
Description=Update proof-of-life status from nginx access logs

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/proof-of-life-check
EOF

cat > /etc/systemd/system/proof-of-life.timer <<'EOF'
[Unit]
Description=Run proof-of-life check every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now proof-of-life.timer

echo "====== 5. Running first check and restarting Flask app ======"
/usr/local/sbin/proof-of-life-check
systemctl restart flaskapp

echo "=================================================="
echo " Proof-of-life monitoring is active."
echo "   Tracked IPs:      $CONFIG (one per line, then wait <=1 min)"
echo "   Status file:      $APP_DIR/proof_of_life.txt"
echo "   Run check now:    /usr/local/sbin/proof-of-life-check"
echo "   Timer status:     systemctl list-timers proof-of-life.timer"
echo "=================================================="
