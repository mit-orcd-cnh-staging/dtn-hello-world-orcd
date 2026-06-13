# Proof-of-Life Monitor (MGHPCC Annual Maintenance)

A small heartbeat monitoring system. A data transfer node (DTN) inside the
data center sends an HTTPS request every 30 seconds to a monitoring web
server hosted outside. The server records every heartbeat and shows:

- **Status page** — `https://$HOST.$DOMAIN` — "last proof of life" per
  tracked IP, with live-ticking age, auto-refreshing every 30 s.
- **ECG monitor** — `https://$HOST.$DOMAIN/static/ecg.png` — each heartbeat
  drawn as a hospital-monitor style beat; healthy rhythm is one beat per
  30 s; channels flatline in red after 90 s of silence.

If the data center loses power or network, the beats stop and the monitor
shows it within about a minute.

Everything ships as **self-installing bash scripts**: copy a script plus
your site config to the target machine, run it as root (one exception noted
below), done. All scripts are safe to re-run.

See `DESIGN.md` for architecture and rationale, `AGENTS.md` for
agent/developer context, and `FUTURE_WORK.md` for the backlog.

## Site configuration (do this first)

All instance-specific values live in one file:

```bash
cp local_settings/site.conf.example local_settings/site.conf
vi local_settings/site.conf     # HOST, DOMAIN, EMAIL, SERVER_IP, DTN_IP, ...
```

`local_settings/site.conf` is **gitignored** — it holds your real hostnames,
IPs, and email and must never be committed to a public repository. The
installers locate it via (in order) the `SITE_CONF` environment variable, a
`local_settings/site.conf` next to the script, or a `site.conf` directly
next to the script (convenient on target machines).

| Key | Meaning |
|---|---|
| `HOST` | Subdomain label of the monitor (FQDN = `$HOST.$DOMAIN`) |
| `DOMAIN` | Parent DNS domain (apex is never used) |
| `EMAIL` | Let's Encrypt contact |
| `SERVER_IP` | Monitor server public IP (pinned into the client's `curl --resolve`) |
| `DTN_IP` | Heartbeat client public IP (seeded as the first tracked IP) |
| `APP_DIR` | Web app directory (keep the default unless you audit embedded paths) |
| `IGNORE_IP` | Optional: admin IP/CIDR excluded from fail2ban bans |

## Requirements

| Role | Tested platform | Needs |
|---|---|---|
| Web server | Debian 12 (bookworm) cloud VM | public IP, DNS A record for the FQDN, ports 22/80/443 open |
| Heartbeat client | RHEL 8 (any systemd Linux with curl works) | outbound HTTPS to the server |

## Server installation (Debian 12)

Copy each installer together with the config, e.g.:

```bash
scp setup-<step>.sh local_settings/site.conf USER@SERVER:
ssh USER@SERVER 'bash setup-<step>.sh'        # finds ./site.conf automatically
```

Run the installers in this order. Step 1 runs as a **regular user with sudo
rights**; all others as **root**.

### 1. Base web stack — `setup-hello-world.sh`

Installs nginx, certbot, a Python venv with Flask and Gunicorn, the
`flaskapp` systemd service (Gunicorn on `127.0.0.1:8000`), an nginx reverse
proxy for the FQDN, and a Let's Encrypt certificate with HTTP→HTTPS
redirect. **Prerequisite:** the FQDN's DNS A record must already point at
the server, or the certbot step fails. Do not add the apex domain — only
the FQDN is requested, deliberately.

### 2. Intrusion protection — `setup-fail2ban.sh` (root)

Installs fail2ban with nftables bans: SSH jail (reads the systemd journal —
Debian 12 cloud images have no auth.log) plus the stock nginx HTTP/HTTPS
jails. Set `IGNORE_IP` in your site.conf so you can't lock yourself out.

### 3. Status page — `setup-proof-of-life.sh` (root)

Installs the tracked-IP config (`/etc/proof-of-life.conf`, seeded with
`$DTN_IP`), the page checker + 1-minute timer, and replaces the Flask app
with the status page. The page updates from a status file on every request;
no service restarts are needed in operation.

### 4. CSV recorder — `setup-pol-csv-logger.sh` (root)

Records every heartbeat from each tracked IP to
`/var/lib/proof-of-life-csv/<ip>.csv` (`epoch,utc_time`), reading the nginx
access log incrementally every 30 s. Duplicate-proof by design: runs
serialize on a lock, and only entries newer than the CSV's own last row are
ever appended. (Needs no site config.)

### 5. ECG renderer — `setup-pol-ecg-plot.sh` (root)

Installs matplotlib (via apt) and a 30-second timer that re-renders
`/var/www/flaskapp/static/ecg.png` from the CSVs. Also usable manually:

```bash
proof-of-life-ecg --window-minutes 30 --output /tmp/ecg.png
```

## Client installation (RHEL 8 DTN)

One script plus the config, run as root:

```bash
scp dtn-hearbeat-generator/setup-dtn-heartbeat.sh local_settings/site.conf root@DTN:
ssh root@DTN 'bash setup-dtn-heartbeat.sh'
```

Installs and enables the `mghpcc-annual-maint-dtn-proof-of-life` service:
an infinite loop curling the server every 30 s as user `nobody`, restarted
automatically, started at boot. The server IP (`$SERVER_IP`) is pinned with
`curl --resolve`, so heartbeats keep flowing even if DNS is down; TLS
certificate validation still uses the real hostname.

Finally, make sure the DTN's **public** IP is listed in
`/etc/proof-of-life.conf` on the server (one IP per line; the installer
seeds it with `$DTN_IP`). All components pick up config changes within a
minute — no restarts.

## Operations

```bash
# Tracked IPs (server)
vi /etc/proof-of-life.conf                  # add/remove IPs; takes effect <1 min

# Health (server)
systemctl status flaskapp nginx
systemctl list-timers 'proof-of-life*'
journalctl -u proof-of-life-csv -e         # any of the timers' services

# Health (client)
systemctl status mghpcc-annual-maint-dtn-proof-of-life
journalctl -u mghpcc-annual-maint-dtn-proof-of-life -f

# Heartbeat data (server)
cat /var/lib/proof-of-life-csv/<ip>.csv
fail2ban-client status sshd                 # who's been banned
```

### Troubleshooting

- **Page shows "never seen" for an IP**: confirm requests from that IP
  appear in `/var/log/nginx/access.log` — the logged `$remote_addr` must
  exactly match the config entry (NAT can surprise you).
- **Certbot failed during step 1**: the FQDN doesn't resolve to this
  server yet, or port 80 is blocked. Fix DNS/firewall and re-run the
  installer; it is idempotent.
- **ECG image is missing**: it appears after the first
  `proof-of-life-ecg.timer` run (~30 s after step 5); check
  `journalctl -u proof-of-life-ecg`.
- **Server IP changed**: update `SERVER_IP` in site.conf and reinstall the
  client (the pinned `--resolve` IP won't follow DNS); update DNS for
  viewers.

## Repository contents

```
local_settings/
  site.conf.example                  # redacted template - copy to site.conf
  site.conf                          # YOUR real settings (gitignored)
setup-hello-world.sh                 # server step 1: flask+gunicorn+nginx+TLS
setup-fail2ban.sh                    # server step 2: ssh/https protection
setup-proof-of-life.sh               # server step 3: status page system
setup-pol-csv-logger.sh              # server step 4: per-IP heartbeat CSVs
setup-pol-ecg-plot.sh                # server step 5: ECG monitor image
dtn-hearbeat-generator/
  setup-dtn-heartbeat.sh             # client: self-installing heartbeat (preferred)
  mghpcc-annual-maint-dtn-proof-of-life.service.template  # unit template
  install.sh                         # client: renders template + installs
README.md  DESIGN.md  AGENTS.md  FUTURE_WORK.md
```
