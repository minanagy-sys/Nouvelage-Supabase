#!/usr/bin/env bash
# Runs ON THE DROPLET, every two minutes, from nouvelage-deploy.timer.
#
# Checks the `release` branch for a build newer than the one running. When
# there is none — the usual case — it exits in well under a second and
# touches nothing.
#
# The droplet's deploy key is READ-ONLY, so nothing here can write to the
# repository, and GitHub holds no key that can reach this machine.
set -euo pipefail

TARGET=${TARGET:-/var/www/nouvelage-website}
LOCK=/run/nouvelage-deploy.lock

# Two overlapping deployments would fight over node_modules mid-install.
exec 9>"$LOCK"
flock -n 9 || { echo "another deployment is running"; exit 0; }

cd "$TARGET"

git fetch -q --depth 1 origin release
LOCAL=$(git rev-parse HEAD 2>/dev/null || echo none)
REMOTE=$(git rev-parse FETCH_HEAD)
[ "$LOCAL" = "$REMOTE" ] && exit 0

echo "==> New build $(git log -1 --format=%s FETCH_HEAD)"

# The build carries no .env and must not delete the one this server owns, nor
# the uploaded media, which exists only here.
git checkout -q --force FETCH_HEAD
git clean -qfd \
  -e backend/.env \
  -e backend/node_modules \
  -e frontend/node_modules \
  -e 'frontend/dist/nouvelage-angular/browser/assets/img/media-library' \
  -e 'frontend/dist/nouvelage-angular/browser/assets/img/uploads'

if [ ! -f backend/.env ]; then
  echo "FATAL: backend/.env is missing — refusing to start with defaults." >&2
  exit 1
fi

echo "==> Installing production dependencies"
( cd backend  && npm ci --omit=dev --no-audit --no-fund )
( cd frontend && npm ci --omit=dev --no-audit --no-fund )

echo "==> Schema and migrations"
# Both are idempotent, so the first deployment onto an empty database needs
# no separate manual step and later ones cost nothing.
( cd backend && npm run setup-db && npm run migrate )

chown -R www-data:www-data "$TARGET"

echo "==> Restarting"
systemctl restart nouvelage-api
systemctl restart nouvelage-ssr

# A unit that restarts "successfully" and then crash-loops is how a site goes
# down quietly. Prove both answer before calling this a release.
check() {
  for _ in $(seq 1 30); do
    curl -sf -o /dev/null --max-time 3 "$2" && { echo "    $1 OK"; return 0; }
    sleep 2
  done
  echo "FATAL: $1 silent at $2 after 60s" >&2
  systemctl status "$3" --no-pager --lines=30 >&2 || true
  return 1
}
check API "http://127.0.0.1:4000/health" nouvelage-api
check SSR "http://127.0.0.1:4200/"       nouvelage-ssr

echo "==> Released $(cat BUILD_ID 2>/dev/null | cut -c1-12)"
