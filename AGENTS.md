# AGENTS.md — Context and Rules for Agents

Read this first. DESIGN.md explains the architecture and why it is shaped
this way; README.md has operator-facing install instructions; FUTURE_WORK.md
is the improvement backlog. This file is the working context: what's where,
the rules, and the mistakes already made so you don't repeat them.

## What this project is

Provisioning and monitoring scripts for a "proof of life" heartbeat system
used during MGHPCC annual maintenance. Two machines are involved:

- **Web server**: Debian 12 cloud VM at `$SERVER_IP`, serving
  `https://$HOST.$DOMAIN` (Flask behind Gunicorn behind Nginx, Let's
  Encrypt TLS). Administered as **root**.
- **Heartbeat client**: a RHEL 8 DTN node (public IP `$DTN_IP`),
  administered as **root**, curls the server every 30 s.

All instance-specific values (`HOST`, `DOMAIN`, `EMAIL`, `SERVER_IP`,
`DTN_IP`, `APP_DIR`, optional `IGNORE_IP`) live in
`local_settings/site.conf`, which installers source at runtime. The real
file is gitignored; `local_settings/site.conf.example` is the committed,
redacted template.

This workspace contains no application repository — every deliverable is a
self-contained bash installer (payloads embedded as heredocs) that is
copied to the target machine together with `site.conf` and run there.
Nothing here executes locally except validation and tests.

## Hard rules

1. **Never commit `local_settings/site.conf` on `main`.** It is gitignored;
   the only place it is versioned is the private repo's `instance-settings`
   branch (committed with `git add -f`). No real hostname, domain, email,
   or IPs may appear in any tracked file on `main` — use config variables
   or RFC 5737 example values (`203.0.113.x`, `198.51.100.x`,
   `example.org`).
2. **Public repo gets fresh snapshots only.** The public repo
   (`mit-orcd-cnh-staging/dtn-hello-world-orcd`) carries a squashed,
   redacted history (orphan commits of the redacted tree), because the
   private repo's full history contains real values from before the
   redaction. Never push the private history or the `instance-settings`
   branch to the public remote.
3. **Self-installing scripts are the deliverable format.** One file, all
   static payloads embedded in quoted heredocs (`<<'EOF'`), config sourced
   at runtime via the shared prologue (`SITE_CONF` env →
   `local_settings/site.conf` → `./site.conf`, validate required keys,
   clear error), root/sudo check, `set -euo pipefail`, idempotent on
   re-run. Validate with `bash -n` and ShellCheck (clean, no suppressions).
4. **Keep the CSV logger and the ECG plotter separate.** The user
   explicitly requires this. They share only `/etc/proof-of-life.conf` and
   the CSV directory. Never merge them with each other or the page checker.
5. **Never put the apex domain in server config.** Only `$HOST.$DOMAIN` has
   an A record for this server. Putting the apex in nginx `server_name` or
   certbot `-d` flags breaks Let's Encrypt validation (this happened).
6. **Dedupe from the output file, not the bookkeeping.** Any component that
   consumes the access log incrementally must treat its own output as the
   dedupe authority (see "duplication incident" below).
7. **Keep the DTN unit's two sources in sync.** The unit exists as a
   template (`dtn-hearbeat-generator/*.service.template`, `@FQDN@` /
   `@SERVER_IP@` placeholders rendered by `install.sh`) and as an unquoted
   heredoc in `setup-dtn-heartbeat.sh` (shell `${FQDN}`/`${SERVER_IP}`).
   Both must render byte-identical units; the heredoc body must contain no
   dollar signs other than those two substitutions.
8. **All timestamps are UTC** end to end, matching nginx's `+0000` logs.
9. **Atomic writes for any file another component reads** (write temp,
   then rename).
10. **Test embedded payloads before delivery** (see test patterns below).

## Repository map

| Path | What it is | Runs as |
|---|---|---|
| `local_settings/site.conf.example` | Redacted config template (committed) | — |
| `local_settings/site.conf` | Real instance settings (gitignored) | — |
| `setup-hello-world.sh` | Web server base: apt, venv, Flask+Gunicorn, `flaskapp` unit, nginx proxy, certbot TLS | regular user w/ sudo (refuses root) |
| `setup-fail2ban.sh` | fail2ban for SSH (systemd backend) + nginx jails, nftables bans; optional `IGNORE_IP` | root |
| `setup-proof-of-life.sh` | Status page system: tracked-IP config (seeded with `$DTN_IP`), page checker, timer, Flask `app.py` (overwrites it) | root |
| `setup-pol-csv-logger.sh` | Per-IP CSV recorder of every tracked query (hardened, see incident); needs no site config | root |
| `setup-pol-ecg-plot.sh` | ECG-style PNG renderer + timer (installs python3-matplotlib) | root |
| `dtn-hearbeat-generator/setup-dtn-heartbeat.sh` | **Preferred client deliverable** — self-installing heartbeat unit | root on the DTN |
| `dtn-hearbeat-generator/{*.service.template,install.sh}` | Unit template + rendering installer (reference path) | root on the DTN |

(The directory name `dtn-hearbeat-generator` is intentionally the user's
spelling; do not "fix" it.)

## Server-side layout (installed state)

- App: `$APP_DIR/{app.py,venv/,proof_of_life.txt,static/ecg.png}`
  (default `/var/www/flaskapp` — embedded payloads hardcode this path, so
  changing `APP_DIR` requires auditing them), `flaskapp.service` (Gunicorn,
  3 workers, `127.0.0.1:8000`).
- Config: `/etc/proof-of-life.conf` — one tracked IP per line, `#`
  comments. Seeded with `$DTN_IP`. Installers never clobber it.
- Page checker: `/usr/local/sbin/proof-of-life-check` (bash) +
  `proof-of-life.{service,timer}` (1 min). Last-seen state in
  `/var/lib/proof-of-life/<ip>`. Status file format:
  `ip|YYYY-MM-DD|HH:MM:SS UTC|epoch` or `ip|never||`. If you change this
  format, update the checker heredoc AND the Flask parser in the same edit.
- CSV logger: `/usr/local/sbin/proof-of-life-csv-logger` (python3 stdlib) +
  `proof-of-life-csv.{service,timer}` (30 s, `AccuracySec=1s`). Data:
  `/var/lib/proof-of-life-csv/<ip>.csv` (`epoch,utc_time`), `state.json`,
  `.lock`.
- ECG: `/usr/local/bin/proof-of-life-ecg` (matplotlib/Agg; CLI flags
  `--window-minutes`, `--output`) + `proof-of-life-ecg.{service,timer}`
  (30 s). Output served at `/static/ecg.png`.
- Flask page behavior: reads status file per request (no restart needed);
  auto-reloads every 30 s (`REFRESH_SECONDS` in `app.py`); ages tick
  client-side via `<span class="age" data-age="...">` + JS using
  time-since-page-load (clock-skew immune).

## Incidents and lessons (do not relearn these)

- **CSV duplication incident**: the logger originally trusted
  `state.json`; a run executed as "first ever" and re-appended full history
  with a second header. Likely triggers: installer race (`enable --now`
  fires the timer's first run concurrently with the installer's manual
  first run) and/or non-atomic state writes. Fix (now in place): `flock`
  serialization, CSV-last-epoch dedupe, atomic+tolerant state handling,
  first run before timer enablement. Any new log consumer must follow the
  same pattern.
- **Apex domain certbot failure**: see hard rule 5.
- **`--m` is not a certbot flag** (`--email` is); the original hand-written
  setup script died at the TLS step because of it.
- **Debian 12 quirks**: PEP 668 forbids system pip (use venv or apt
  packages, e.g. `python3-matplotlib`); cloud images lack rsyslog so
  fail2ban's sshd jail needs `backend = systemd`; `needrestart` hangs apt
  without `DEBIAN_FRONTEND=noninteractive`.
- **systemd timers**: default `AccuracySec` is 1 min — set `AccuracySec=1s`
  for 30 s cadences. `enable --now` on a timer whose `OnBootSec` is long
  past can fire the service immediately — don't race it with a manual run.
- **DTN heartbeat pins the server IP** (`curl --resolve
  $FQDN:443:$SERVER_IP`) to survive DNS outages; TLS still validates
  against the hostname. If the server IP changes, update `SERVER_IP` in
  site.conf and reinstall the client (DNS alone won't fix it).
- **`$USER` under sudo is root** — installers that need the invoking user
  must use `${SUDO_USER:-$USER}` and refuse plain root where appropriate.

## Test patterns (used throughout; reuse them)

- Extract an embedded payload:
  `awk '/^cat > <path> <<.PYEOF.$/{f=1;next} f&&/^PYEOF$/{exit} f' installer.sh`
- Test embedded Python with paths rewritten into a sandbox via `sed`, then
  run real scenarios (the logger's suite covers: initial read, dedupe
  re-run, incremental, rotation, deleted state, corrupted state, concurrent
  runs).
- Test the Flask page by stubbing the `flask` module, `exec`ing `app.py`
  with `__file__` set, overriding `STATUS_FILE`, and asserting on rendered
  HTML.
- The Python `PAGE` template uses `str.format` — literal braces in embedded
  JS/CSS must be doubled (`{{ }}`).
- ECG rendering was verified by generating synthetic CSVs (healthy 30 s
  rhythm + a flatlined channel) and inspecting the PNG.
- Config-sourcing scripts: test with `SITE_CONF` pointing at a sandbox
  conf; root-requiring scripts then stop at the root check, which proves
  config loading and validation ran. Verify the DTN unit renders
  identically from the template and the embedded heredoc.

## Deployment

```bash
scp <installer>.sh local_settings/site.conf root@<target>:
ssh root@<target> 'bash <installer>.sh'    # finds ./site.conf automatically
```

`setup-hello-world.sh` is the exception (regular user with sudo). Server
install order on a fresh VM: hello-world → fail2ban → proof-of-life →
csv-logger → ecg-plot; then the DTN client. Full instructions in README.md.

## Git remotes

- `origin` (private, `christophernhill/setup-hello-world-orcd`): full
  history on `main`, plus `instance-settings` branch carrying the real
  `site.conf` (forced add).
- `staging` (public, `mit-orcd-cnh-staging/dtn-hello-world-orcd`): redacted
  orphan-history `main` only. To publish updates, create a fresh orphan
  snapshot commit of the redacted tree — never push private history.
