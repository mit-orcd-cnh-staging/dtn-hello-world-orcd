# DESIGN.md — Proof-of-Life Monitoring System

## Purpose

This project provisions and operates a small "proof of life" monitoring
system for the MGHPCC annual maintenance window. A client machine (an ORCD
data transfer node) sends an HTTPS heartbeat every 30 seconds to a small
monitoring web server running outside the data center. The web server
records the heartbeats and presents them two ways: a self-refreshing status
page and a hospital-bedside-monitor style ECG image. If the data center (or
the DTN's network path) goes down, the heartbeats stop and the monitor shows
it within a minute.

## Topology

```
RHEL 8 DTN (public IP $DTN_IP)                  Debian 12 cloud VM ($SERVER_IP)
+--------------------------------+              +----------------------------------+
| mghpcc-annual-maint-dtn-       |   HTTPS GET  | nginx (TLS, Let's Encrypt)       |
| proof-of-life.service          | -----------> |   -> gunicorn :8000 (flask app)  |
| curl --resolve ... every 30s   |    every 30s |   access.log = source of truth   |
+--------------------------------+              |                                  |
                                                | consumers of access.log:         |
   viewers --------------------------https----> |  1. proof-of-life-check (page)   |
   https://$HOST.$DOMAIN                        |  2. proof-of-life-csv-logger     |
   https://.../static/ecg.png                   |  3. proof-of-life-ecg (plot,     |
                                                |     reads CSVs from #2)          |
                                                +----------------------------------+
```

Instance specifics (hostnames, IPs, email) live in `local_settings/site.conf`
(gitignored; see `site.conf.example`), sourced by the installers at runtime.

## Core design decisions

### The nginx access log is the single source of truth

No application-level beacon protocol exists. A heartbeat is simply an HTTPS
GET, and "a query arrived" is defined as "a line appeared in
`/var/log/nginx/access.log`". This keeps the client trivial (one curl), makes
any HTTP client a valid heartbeat source, and means the monitoring pipeline
can be rebuilt at any time by re-reading the log. The costs: timestamp
resolution is 1 second, and history is bounded by log rotation (mitigated by
the CSV logger persisting events to its own files, and the page checker
persisting last-seen state).

### Self-contained installers, no configuration management

Every deliverable is a self-installing bash script with all static payloads
(Python programs, systemd units, nginx/flask config) embedded as quoted
heredocs. Instance-specific values (host, domain, email, IPs) are sourced
at runtime from `local_settings/site.conf` — a gitignored file with a
committed redacted template — so deployment is `scp` of the script plus the
config, then `bash`. This was chosen over ansible/git-on-server for minimal
footprint on machines we may only touch during a maintenance window. All installers are idempotent: re-running is
always safe (configs are not clobbered, services are restarted not started,
certbot won't re-issue unnecessarily).

### Independent components, file-based interfaces

The server-side pipeline is four components that communicate only through
files, each with its own installer, systemd units, and state:

| Component | Reads | Writes | Cadence |
|---|---|---|---|
| Flask app + nginx | `proof_of_life.txt` | `access.log` | per request |
| Page checker (`proof-of-life-check`, bash) | `access.log`, config | `proof_of_life.txt`, state in `/var/lib/proof-of-life/` | 1 min |
| CSV logger (`proof-of-life-csv-logger`, python) | `access.log`, config | `/var/lib/proof-of-life-csv/<ip>.csv`, `state.json` | 30 s |
| ECG plotter (`proof-of-life-ecg`, python+matplotlib) | CSVs, config | `/var/www/flaskapp/static/ecg.png` | 30 s |

Shared configuration is one file, `/etc/proof-of-life.conf` (one tracked IP
per line). Adding an IP there propagates to all components within a minute
with no restarts. The CSV logger and ECG plotter are deliberately kept
separate (per project requirement): the plotter could be replaced or
removed without touching data collection.

All cross-component file writes are atomic (write temp, `mv`/`os.replace`)
so a reader can never observe a half-written file.

### Heartbeat client: dumb, robust, DNS-independent

The DTN heartbeat is a systemd service running an infinite
`curl && sleep 30` loop as user `nobody`, with `Restart=always` and boot
enablement. Two deliberate robustness choices:

- A failed curl never stops the loop — during an outage (exactly when the
  heartbeat matters) it must keep trying.
- `curl --resolve $FQDN:443:$SERVER_IP` pins the server IP inside the
  unit, so heartbeats survive DNS outages while TLS SNI and certificate
  validation still use the real hostname. Trade-off: DNS is bypassed even
  when healthy; `SERVER_IP` in site.conf must be updated (and the client
  reinstalled) if the server moves.

### Correctness under failure: the duplication incident

The CSV logger originally trusted its `state.json` (log inode + byte offset)
alone. A real incident produced a duplicated history block with a second
header: a run executed as a "first ever" run while earlier data still
existed. Root-cause candidates were an installer race (`systemctl enable
--now` fires the timer's first run concurrently with the installer's manual
first run) and non-atomic state writes. The fix changed the trust model:

- **The CSV itself is the dedupe authority.** Before appending, the logger
  reads the file's last epoch and appends only strictly newer entries. Any
  state loss now costs a harmless full log re-read, never duplicate rows.
- Runs serialize on an `flock`; state writes are atomic; corrupt state is
  tolerated; the installer runs once before enabling the timer.

This "derive safety from the output file, not the bookkeeping" pattern is
the recommended approach for any future log-consuming component.

### Presentation choices

- The Flask status page reads its data file per request, so data updates
  require no Gunicorn restart. The page self-reloads every 30 s with a
  visible countdown; the "time since last message" ages tick client-side
  every second using time-since-page-load (immune to client clock skew),
  re-syncing to server truth on each reload.
- The ECG image renders each query as a synthetic PQRST heartbeat on a
  black screen, one channel per IP, with gridlines at the 30 s healthy
  interval, a per-channel rhythm readout, and a red FLATLINE alarm after
  90 s of silence. A static PNG regenerated every 30 s was chosen over a
  live web component for simplicity and embeddability.
- All timestamps everywhere are UTC, matching nginx's `+0000` log timezone.

### Security posture

- Gunicorn binds to localhost only; nginx terminates TLS (Let's Encrypt,
  auto-renewed) and is the only exposed service besides SSH.
- fail2ban protects SSH (systemd journal backend — Debian 12 cloud images
  have no rsyslog) and HTTP/HTTPS (stock nginx jails), banning via nftables
  with escalating ban times.
- The heartbeat client runs unprivileged (`User=nobody`,
  `NoNewPrivileges=yes`).

## Known limitations

- 1-second log resolution: two queries in the same second draw as one beat,
  and the CSV logger's dedupe boundary can drop a same-second query at a
  run boundary. Irrelevant at a 30 s cadence; would matter for fast sources.
- The web app and services run as the provisioning user rather than a
  dedicated service account (see FUTURE_WORK.md).
- Site constants are centralized in `local_settings/site.conf`, but a
  changed `SERVER_IP` still requires reinstalling the DTN client (the
  pinned `--resolve` IP does not follow DNS).
- CSVs grow unboundedly (~2,880 rows/day/IP); no retention policy yet.

See FUTURE_WORK.md for the improvement backlog.
