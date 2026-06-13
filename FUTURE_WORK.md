# FUTURE_WORK.md — Improvement Backlog

This file replaces the original ERRORS.md (a review of the first
hand-written setup script; all bugs found there were fixed long ago and the
historical detail now lives in git history and AGENTS.md "Incidents and
lessons"). What remains useful is the forward-looking backlog, collected
here.

## Security and robustness

- **Dedicated service user.** The Flask app and Gunicorn run as the
  provisioning user. Create a `flaskapp` system user
  (`useradd --system --shell /usr/sbin/nologin`), chown the app directory,
  and set `User=`/`Group=` in the unit, plus basic hardening
  (`NoNewPrivileges=yes`, `ProtectSystem=full`, `PrivateTmp=yes`). The same
  treatment fits the monitoring services, which currently run as root but
  only need read access to nginx logs and write access to their own
  directories.
- **Firewall coverage.** The installers assume ports 22/80/443 are handled
  by the cloud provider. Add explicit `ufw`/security-group notes or
  automation, especially if the server is ever redeployed elsewhere.
- **fail2ban ignoreip** is a manual pre-install edit; consider prompting or
  auto-detecting the installing SSH connection's source IP.

## Deployment quality of life

- **DNS pre-flight check** in `setup-hello-world.sh`: verify the FQDN
  resolves to this machine's public IP before invoking certbot, producing a
  clear error instead of a certbot failure.
- **End-of-install smoke tests**: curl Gunicorn directly
  (`127.0.0.1:8000`), then the public HTTPS URL, and check
  `systemctl is-active` for each installed unit, so "Setup complete" is
  verified rather than asserted.
- ~~Centralize site constants.~~ Done: all instance values now live in
  `local_settings/site.conf` (gitignored), sourced by the installers at
  runtime. Remaining idea: a build step producing fully baked single-file
  installers in `dist/` for targets where copying two files is awkward.
- **Separate provisioning from application code.** `app.py` is embedded in
  an installer heredoc; re-running `setup-proof-of-life.sh` overwrites any
  manual edits. If the app grows beyond one file, deploy it from this repo
  (or pip requirements) instead of heredocs, and pin dependency versions.

## Monitoring features

- **CSV retention/rotation.** CSVs grow ~2,880 rows/day per IP with no
  pruning. Add monthly rollover or a retention window, and teach the ECG
  plotter to read only the recent tail (it currently scans whole files).
- **Alerting.** The system is display-only. A natural next step: a small
  checker that emails/Slacks when any tracked IP flatlines (no beat for
  N minutes), reusing the CSV data.
- **ECG page wrapper.** Serve a small auto-refreshing HTML page around
  `ecg.png` (or embed it in the status page) so viewers don't need to
  refresh the raw image; could also add per-channel beat counts and uptime
  percentages.
- **Multiple heartbeat sources.** Tracking works per source IP. For hosts
  behind NAT (shared egress IP), heartbeats are indistinguishable; a
  per-host URL path (e.g. `GET /beat/<hostname>`) recorded by the logger
  would disambiguate — requires extending the log parsing and config format.
- **Sub-second timing.** nginx logs at 1 s resolution; if finer rhythm
  analysis is ever wanted, log `$msec` in a custom nginx log format and
  extend the CSV logger's parser.

## Client (DTN) improvements

- **Heartbeat jitter/drift.** The loop is `curl; sleep 30`, so the period
  is 30 s + request time and drifts slowly. If exact phase matters, switch
  to a systemd timer with `OnCalendar`/`AccuracySec=1s` or compute sleep
  from wall clock.
- **Pinned IP fallback.** `--resolve` bypasses DNS always, not just during
  outages. A small wrapper could try DNS first and fall back to the pinned
  IP, getting resilience without losing the ability to follow a DNS move.
- **Fleet rollout.** `install.sh`/`setup-dtn-heartbeat.sh` target one DTN;
  for many clients, parameterize the unit name and consider packaging (RPM)
  instead of script installs.

## Testing

- A `make test` (or single `run-tests.sh`) that re-runs the existing
  sandbox suites — logger scenarios (initial/dedupe/rotation/state-loss/
  concurrency), Flask page render assertions, ECG render with synthetic
  CSVs — so they're one command instead of recipes in AGENTS.md.
- An end-to-end test against a disposable VM/container (nginx + fake log
  writer + all timers) to catch integration regressions like the CSV
  duplication incident before deployment.
