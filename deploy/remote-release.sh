#!/usr/bin/env bash
# Runs ON THE DROPLET, piped in over SSH by .github/workflows/deploy.yml.
# rsync has already put the new build in $DEPLOY_PATH; this finishes the job.
#
# It assumes the one-time setup in deploy/SERVER-SETUP.md has been done:
# node, MySQL, the two systemd units, and a real backend/.env.
set -euo pipefail

: "${DEPLOY_PATH:?DEPLOY_PATH must be set}"
cd "$DEPLOY_PATH"

BUILD_ID="$(cat BUILD_ID 2>/dev/null || echo unknown)"
echo "==> Releasing ${BUILD_ID:0:12} into $DEPLOY_PATH"

# A missing .env means the API would fall back to development defaults, or
# refuse to boot, AFTER we have already swapped the files. Catch it first.
if [ ! -f backend/.env ]; then
  echo "FATAL: backend/.env is missing on this server." >&2
  echo "       Create it from backend/.env.example before deploying." >&2
  exit 1
fi

echo "==> Installing production dependencies"
# Native modules (sharp, bcrypt) are compiled for THIS machine, not the CI
# runner, which is why they are installed here rather than shipped.
( cd backend  && npm ci --omit=dev --no-audit --no-fund )
( cd frontend && npm ci --omit=dev --no-audit --no-fund )

echo "==> Applying the schema and any pending migrations"
# setup-db is idempotent (IF NOT EXISTS / INSERT IGNORE), so running it every
# time costs nothing and means the FIRST deployment onto a fresh database
# needs no separate manual step.
( cd backend && npm run setup-db && npm run migrate )

echo "==> Restarting services"
systemctl restart nouvelage-api
systemctl restart nouvelage-ssr

# A restart that "succeeds" and then crash-loops is the failure mode that
# takes a site down quietly. Prove both processes actually answer before
# reporting the deployment green.
check() {
  local name="$1" url="$2"
  for _ in $(seq 1 30); do
    if curl -sf -o /dev/null --max-time 3 "$url"; then
      echo "    $name OK"
      return 0
    fi
    sleep 2
  done
  echo "FATAL: $name did not answer at $url after 60s" >&2
  systemctl status "$3" --no-pager --lines=30 >&2 || true
  return 1
}

echo "==> Health checks"
check "API" "http://127.0.0.1:4000/health" nouvelage-api
check "SSR" "http://127.0.0.1:4200/"       nouvelage-ssr

echo "==> Released ${BUILD_ID:0:12}"
