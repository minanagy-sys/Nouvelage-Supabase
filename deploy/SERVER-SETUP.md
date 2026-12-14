# Droplet setup

Superseded by two files:

- **`deploy/bootstrap-droplet.sh`** — does the setup, in one idempotent run.
- **`docs/DEPLOYMENT-HANDOFF.md`** — what to run, in what order, and what to
  watch out for on a live machine.

Deployment is pull-based: Actions publishes a `release` branch, and a systemd
timer on the droplet picks it up. GitHub holds no key that can reach the
server.
