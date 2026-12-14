#!/usr/bin/env bash
# One-time droplet preparation for the MySQL/SSR stack.
#
#   scp deploy/bootstrap-droplet.sh root@HOST:/root/
#   ssh root@HOST 'bash /root/bootstrap-droplet.sh'
#
# It installs the new stack BESIDE the running site. It does not touch
# /var/www/nouvelage, does not edit nginx, and does not stop anything that is
# serving traffic today. nouvelage.clinic keeps being served by the old stack
# until someone points nginx at the new one deliberately.
#
# Idempotent: run it again after a half-finished attempt and it picks up where
# it left off rather than starting over or duplicating anything.
set -euo pipefail

TARGET=/var/www/nouvelage-website
OLD_SITE=/var/www/nouvelage
MYSQL_CONTAINER=nouvelage-mysql
MYSQL_PORT=3307
# Override if the repository ever moves.
REPO_SLUG=${REPO_SLUG:-error-team-yv/Nouvelage-Website}

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33m    ! %s\033[0m\n' "$*"; }
ok()   { printf '    ✓ %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || { echo "Run this as root." >&2; exit 1; }

# ---------------------------------------------------------------------------
say "1/7  Node 22"
# ---------------------------------------------------------------------------
node_major() { node -v 2>/dev/null | sed 's/^v//' | cut -d. -f1; }
if command -v node >/dev/null && [ "$(node_major)" -ge 22 ] 2>/dev/null; then
  ok "already $(node -v)"
else
  # Other apps on this box run on the system node. NodeSource upgrades it in
  # place, so check what is there before changing it underneath them.
  if command -v node >/dev/null; then
    warn "node $(node -v) is installed and other apps on this machine use it."
    warn "Installing Node 22 will upgrade it for ALL of them."
    if [ -r /dev/tty ]; then read -r -p "    Continue? [y/N] " reply </dev/tty; else reply=n; fi
    [ "$reply" = y ] || { echo "Stopped. Install Node 22 yourself, then re-run."; exit 1; }
  fi
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y nodejs
  ok "installed $(node -v)"
fi

# ---------------------------------------------------------------------------
say "2/7  MySQL container on 127.0.0.1:${MYSQL_PORT}"
# ---------------------------------------------------------------------------
command -v docker >/dev/null || { echo "docker is not installed." >&2; exit 1; }

if docker ps -a --format '{{.Names}}' | grep -qx "$MYSQL_CONTAINER"; then
  ok "container '$MYSQL_CONTAINER' already exists"
  docker start "$MYSQL_CONTAINER" >/dev/null 2>&1 || true
  DB_PASSWORD="$(docker inspect "$MYSQL_CONTAINER" \
    --format '{{range .Config.Env}}{{println .}}{{end}}' \
    | sed -n 's/^MYSQL_PASSWORD=//p')"
  [ -n "$DB_PASSWORD" ] || { echo "Could not read the password back." >&2; exit 1; }
else
  DB_PASSWORD="$(openssl rand -hex 24)"
  # Bound to 127.0.0.1 deliberately: the database must be reachable from this
  # machine only, never from the internet.
  docker run -d --name "$MYSQL_CONTAINER" --restart unless-stopped \
    -p "127.0.0.1:${MYSQL_PORT}:3306" \
    -e MYSQL_DATABASE=nouvelage \
    -e MYSQL_USER=nouvelage \
    -e MYSQL_PASSWORD="$DB_PASSWORD" \
    -e MYSQL_RANDOM_ROOT_PASSWORD=1 \
    -v nouvelage-mysql:/var/lib/mysql \
    mysql:8.4 \
    --character-set-server=utf8mb4 --collation-server=utf8mb4_unicode_ci >/dev/null
  ok "created, waiting for it to accept connections"
  for _ in $(seq 1 60); do
    docker exec "$MYSQL_CONTAINER" mysqladmin ping -h 127.0.0.1 --silent 2>/dev/null && break
    sleep 2
  done
fi
docker exec "$MYSQL_CONTAINER" mysqladmin ping -h 127.0.0.1 --silent 2>/dev/null \
  && ok "MySQL is answering" \
  || { echo "MySQL did not come up — check: docker logs $MYSQL_CONTAINER" >&2; exit 1; }

# ---------------------------------------------------------------------------
say "3/7  Secrets already in use by the live site"
# ---------------------------------------------------------------------------
# The prize wheel's links are signed with GIFT_SECRET. Links are already in
# customers' hands, so this value must be CARRIED OVER, never regenerated.
HARVESTED=""
LIVE_PID="$(pgrep -f 'node .*upload-server.js' | head -1 || true)"
if [ -n "$LIVE_PID" ] && [ -r "/proc/$LIVE_PID/environ" ]; then
  HARVESTED="$(tr '\0' '\n' < "/proc/$LIVE_PID/environ" \
    | grep -E '^(GIFT_SECRET|GIFT_ADMIN_KEY|ODOO_URL|ODOO_DB|ODOO_LOGIN|ODOO_API_KEY|ODOO_LEAD_USER_ID|ODOO_LEAD_TEAM_ID|WHEEL_ODDS)=' || true)"
fi

if [ -n "$HARVESTED" ]; then
  ok "read $(printf '%s\n' "$HARVESTED" | wc -l | tr -d ' ') value(s) from the running site"
  printf '%s\n' "$HARVESTED" | sed 's/=.*/= (carried over)/' | sed 's/^/      /'
else
  warn "could not read them from the running process."
  warn "The wheel and the CRM push stay OFF until you fill them in by hand."
  warn "Every /g/<token> link already sent needs the SAME GIFT_SECRET."
fi

# WHEEL_ODDS was the old name for the same setting.
HARVESTED="$(printf '%s\n' "$HARVESTED" | sed 's/^WHEEL_ODDS=/GIFT_WHEEL_ODDS=/')"

# ---------------------------------------------------------------------------
say "4/7  Release directory and .env"
# ---------------------------------------------------------------------------
mkdir -p "$TARGET/backend" "$TARGET/frontend"

if [ -f "$TARGET/backend/.env" ]; then
  ok ".env already exists — left untouched"
else
  umask 077
  {
    echo "NODE_ENV=production"
    echo "PORT=4000"
    echo
    echo "DB_HOST=127.0.0.1"
    echo "DB_PORT=${MYSQL_PORT}"
    echo "DB_USER=nouvelage"
    echo "DB_PASSWORD=${DB_PASSWORD}"
    echo "DB_NAME=nouvelage"
    echo
    echo "ADMIN_JWT_SECRET=$(openssl rand -hex 48)"
    echo "ADMIN_JWT_EXPIRES=12h"
    echo "IP_HASH_SALT=$(openssl rand -hex 32)"
    echo
    echo "CORS_ORIGINS=https://www.nouvelage.clinic,https://nouvelage.clinic"
    echo "UPLOADS_DIR=../frontend/dist/nouvelage-angular/browser/assets/img"
    echo
    echo "GIFT_LINK_BASE=https://nouvelage.clinic"
    echo "GIFT_ENDS_AT=2027-02-01T00:00:00+02:00"
    [ -n "$HARVESTED" ] && printf '%s\n' "$HARVESTED"
  } > "$TARGET/backend/.env"
  chmod 600 "$TARGET/backend/.env"
  ok "written — deployments never overwrite this file"
fi
chown -R www-data:www-data "$TARGET"

# ---------------------------------------------------------------------------
say "5/7  systemd units"
# ---------------------------------------------------------------------------
for unit in api ssr; do
  if [ "$unit" = api ]; then
    DESC="Nouvelage API (Express + MySQL)"
    WORKDIR="$TARGET/backend"
    EXEC="/usr/bin/node src/server.js"
    EXTRA="EnvironmentFile=$TARGET/backend/.env"
    WRITES="ReadWritePaths=$TARGET/frontend/dist/nouvelage-angular/browser/assets/img"
  else
    DESC="Nouvelage Angular SSR server"
    WORKDIR="$TARGET/frontend"
    EXEC="/usr/bin/node dist/nouvelage-angular/server/server.mjs"
    EXTRA="Environment=PORT=4200"
    WRITES=""
  fi
  cat > "/etc/systemd/system/nouvelage-${unit}.service" <<UNIT
[Unit]
Description=${DESC}
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${WORKDIR}
Environment=NODE_ENV=production
${EXTRA}
ExecStart=${EXEC}
Restart=always
RestartSec=3
User=www-data
Group=www-data
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
${WRITES}
StandardOutput=journal
StandardError=journal
SyslogIdentifier=nouvelage-${unit}

[Install]
WantedBy=multi-user.target
UNIT
  ok "nouvelage-${unit}.service"
done
systemctl daemon-reload
# Enabled but NOT started: there is no code to run until the first deployment.
systemctl enable nouvelage-api nouvelage-ssr >/dev/null 2>&1
ok "enabled (they start on the first deployment)"


# ---------------------------------------------------------------------------
say "6/7  Read-only deploy key and the release checkout"
# ---------------------------------------------------------------------------
# The droplet PULLS. This key can read the repository and nothing else, and
# GitHub never holds a credential that can reach this machine.
KEY=/root/.ssh/nouvelage-release
if [ -f "$KEY" ]; then
  ok "key already exists at $KEY"
else
  mkdir -p /root/.ssh && chmod 700 /root/.ssh
  ssh-keygen -t ed25519 -f "$KEY" -N '' -C 'nouvelage-droplet-readonly' >/dev/null
  ok "generated"
fi

# Pin GitHub's host key so the first fetch cannot be answered by someone else.
ssh-keyscan -t ed25519 github.com 2>/dev/null >> /root/.ssh/known_hosts
sort -u -o /root/.ssh/known_hosts /root/.ssh/known_hosts

GIT_SSH_COMMAND="ssh -i $KEY -o IdentitiesOnly=yes -o BatchMode=yes"
export GIT_SSH_COMMAND

if git -C "$TARGET" rev-parse --git-dir >/dev/null 2>&1; then
  ok "release checkout already set up"
else
  cat <<EOS

  Add this PUBLIC key to the repository, as a deploy key:

    github.com/${REPO_SLUG} → Settings → Deploy keys → Add deploy key
    Title: droplet (read-only)     Leave "Allow write access" UNCHECKED

  ------------------------------------------------------------------
$(cat "${KEY}.pub")
  ------------------------------------------------------------------

EOS
  if [ -r /dev/tty ]; then
    read -r -p "  Press Enter once the key is saved on GitHub… " _ </dev/tty
  else
    warn "no terminal attached, so I cannot wait here."
    warn "Save the key above on GitHub, then run this script again."
    exit 0
  fi

  git init -q "$TARGET"
  git -C "$TARGET" remote add origin "git@github.com:${REPO_SLUG}.git" 2>/dev/null \
    || git -C "$TARGET" remote set-url origin "git@github.com:${REPO_SLUG}.git"

  if git -C "$TARGET" fetch -q --depth 1 origin release 2>/dev/null; then
    git -C "$TARGET" checkout -q --force FETCH_HEAD
    chown -R www-data:www-data "$TARGET"
    ok "release branch checked out"
  else
    warn "could not fetch the release branch."
    warn "Either the key is not saved yet, or no build has run on main."
    warn "Fix that, then re-run this script — nothing else needs redoing."
  fi
fi

# ---------------------------------------------------------------------------
say "7/7  The deploy timer"
# ---------------------------------------------------------------------------
if [ -f "$TARGET/deploy/pull-deploy.sh" ]; then
  install -m 755 "$TARGET/deploy/systemd/nouvelage-deploy.service" /etc/systemd/system/
  install -m 644 "$TARGET/deploy/systemd/nouvelage-deploy.timer"   /etc/systemd/system/
  chmod +x "$TARGET/deploy/pull-deploy.sh"
  systemctl daemon-reload
  systemctl enable --now nouvelage-deploy.timer >/dev/null 2>&1
  ok "checking for a new build every two minutes"
else
  warn "the release branch is not checked out yet, so the timer was not installed."
  warn "Re-run this script once the deploy key works."
fi

cat <<EOS

  ------------------------------------------------------------------
  Done. Nothing in this script touched ${OLD_SITE} or nginx —
  the live site is exactly as it was.

  From here the droplet deploys itself: push to main, Actions builds,
  and within two minutes this machine picks it up.

    watch it:      journalctl -u nouvelage-deploy -f
    force a check: systemctl start nouvelage-deploy

  STILL TO DO, after the first deployment lands:

   1. media (this is also how the four doctors missing from git arrive)
        rsync -a ${OLD_SITE}/public/assets/img/media-library/ \\
          ${TARGET}/frontend/dist/nouvelage-angular/browser/assets/img/media-library/
        chown -R www-data:www-data ${TARGET}/frontend/dist

   2. content — see MIGRATION.md. bookings, contact_submissions and
      settings are NOT in the public export; they need the pg_dump route.

   3. the admin account
        cd ${TARGET}/backend
        ADMIN_EMAIL=admin@nouvelage.com ADMIN_PASSWORD='...' npm run create-admin

   4. test on a spare hostname BEFORE pointing nouvelage.clinic anywhere.
  ------------------------------------------------------------------
EOS
