# Droplet setup — once, by hand

After this, every push to `main` deploys itself. Nothing here is repeated.

The new stack is installed **beside** the running site, never on top of it:
`/var/www/nouvelage` keeps serving nouvelage.clinic until you switch nginx
over deliberately. Until that last step, every command below is safe to run
on a working production machine.

```
browser ──▶ nginx ──┬── /api/   ──▶ 127.0.0.1:4000   nouvelage-api   (Express)
                    ├── /g/     ──▶ 127.0.0.1:4200   nouvelage-ssr   (Angular SSR)
                    └── /       ──▶ 127.0.0.1:4200   nouvelage-ssr
                                        │
                                        └──▶ MySQL 8.4 on 127.0.0.1:3307
```

---

## 1. Node 22

```bash
curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
apt-get install -y nodejs
node -v            # must print v22.x
```

## 2. MySQL

The droplet already runs a MySQL container for an unrelated app, so this one
gets its own container and its own port. Nothing existing is touched.

```bash
mkdir -p /var/www/nouvelage-website
cd /var/www/nouvelage-website

docker run -d --name nouvelage-mysql --restart unless-stopped \
  -p 127.0.0.1:3307:3306 \
  -e MYSQL_DATABASE=nouvelage \
  -e MYSQL_USER=nouvelage \
  -e MYSQL_PASSWORD='<a long random password>' \
  -e MYSQL_RANDOM_ROOT_PASSWORD=1 \
  -v nouvelage-mysql:/var/lib/mysql \
  mysql:8.4 \
  --character-set-server=utf8mb4 --collation-server=utf8mb4_unicode_ci
```

Bound to `127.0.0.1` on purpose: the database must not be reachable from the
internet, only from processes on this machine.

## 3. The release directory

```bash
mkdir -p /var/www/nouvelage-website
chown -R www-data:www-data /var/www/nouvelage-website
```

## 4. `backend/.env`

The deployment **never** overwrites this file, and the API refuses to start
without it. Copy `backend/.env.example` and fill it in.

```bash
install -o www-data -g www-data -m 600 /dev/null \
  /var/www/nouvelage-website/backend/.env
```

Values that matter:

| Variable | Where it comes from |
|---|---|
| `DB_PORT=3307` | the container above |
| `DB_PASSWORD` | the password you just generated |
| `ADMIN_JWT_SECRET` | `openssl rand -hex 48` |
| `IP_HASH_SALT` | `openssl rand -hex 32` |
| `ODOO_*` | the Odoo bot account — see below |
| `GIFT_SECRET` | **must be the value the live server already uses** |

> **`GIFT_SECRET` is not a new secret.** Links already sent to customers are
> signed with the current one. Read it off the running process before you
> write anything:
>
> ```bash
> tr '\0' '\n' < /proc/$(pgrep -f 'node.*upload-server.js' | head -1)/environ \
>   | grep -E '^(GIFT_SECRET|GIFT_ADMIN_KEY|ODOO_|WHEEL_ODDS)'
> ```
>
> A different secret invalidates every link already in a customer's hands.

## 5. Schema and content

```bash
cd /var/www/nouvelage-website/backend
npm ci --omit=dev
npm run setup-db          # creates the tables
npm run migrate           # applies migrations
```

Then the live content. `scripts/export-live-to-mysql.js` reads the public
Supabase API and writes a SQL file — but the anon role cannot see
`bookings`, `contact_submissions` or `settings`, so those three need the
`pg_dump` route in `MIGRATION.md`. Do not call the migration finished with
the booking history missing.

Finally, an admin account:

```bash
ADMIN_EMAIL=admin@nouvelage.com ADMIN_PASSWORD='<at least 10 chars>' \
  npm run create-admin
```

`admin@nouvelage.com` is the account that exists on the live Supabase
stack — matching it keeps one login across the switch.

## 6. Media

Images live on disk, not in the database, and the deployment deliberately
leaves them alone. Copy the existing tree across once:

```bash
rsync -a /var/www/nouvelage/public/assets/img/media-library/ \
         /var/www/nouvelage-website/frontend/dist/nouvelage-angular/browser/assets/img/media-library/
chown -R www-data:www-data /var/www/nouvelage-website/frontend/dist
```

This is also how the four doctors missing from git
(`merna-ashraf`, `hossam-shehab`, `mai-soffar`, `mirna-abdelkader`)
reach the new site — their photos are already on this machine.

## 7. Services

```bash
cp /var/www/nouvelage-website/deploy/systemd/*.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now nouvelage-api nouvelage-ssr
systemctl status nouvelage-api nouvelage-ssr --no-pager
```

## 8. Deploy key

On the droplet:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/github-deploy -N '' -C 'github-actions'
cat ~/.ssh/github-deploy.pub >> ~/.ssh/authorized_keys
cat ~/.ssh/github-deploy      # the PRIVATE half — paste into GitHub, then delete it here
```

In the repository → Settings → Secrets and variables → Actions:

| Secret | Value |
|---|---|
| `DEPLOY_HOST` | the droplet's address |
| `DEPLOY_USER` | `root` |
| `DEPLOY_SSH_KEY` | the private key printed above |
| `DEPLOY_PATH` | `/var/www/nouvelage-website` |

Then remove the private key from the droplet — GitHub has it now:

```bash
rm ~/.ssh/github-deploy
```

## 9. Test it before cutting over

Point a spare hostname — say `new.nouvelage.clinic` — at the new services
using `nginx.conf.example`, and leave `nouvelage.clinic` alone. Push to
`main`, watch the Actions run go green, and click around the staging host:
the homepage, a service popup, a doctor profile, the booking form, the admin
dashboard, and one real `/g/<token>` link.

## 10. Cutover

Only once step 9 is clean. Change the `server_name` in the live nginx block
to the new upstreams, `nginx -t`, `systemctl reload nginx`. Keep the old
`/var/www/nouvelage` directory untouched for a week — reverting is then one
nginx edit, not a restore.
