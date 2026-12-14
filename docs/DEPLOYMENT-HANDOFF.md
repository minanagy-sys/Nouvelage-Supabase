# Deployment handoff

Everything a session with SSH access to the droplet needs in order to finish
this. Written for someone who was not in the conversation that produced it.

> **Read §1 before running anything.** `nouvelage.clinic` is live and taking
> bookings, and one of the things on that server exists in no repository.

---

## 1. Ground rules

**`/var/www/nouvelage` is production and it is not reproducible.**
It is a git checkout of `Jerkox/Nouvelage` with **93 uncommitted changed
files** on top of it. Those changes exist on that disk and in two backups —
nowhere else. Do not `git checkout`, `git stash`, `git clean`, `git reset`,
or delete anything inside it.

The backups, both verified by SHA-256 against the server:

| File | Size | What it holds |
|---|---|---|
| `/root/nouvelage-uncommitted-2026-12-14.patch` | 8.7 MB | the tracked-file diff |
| `/root/nouvelage-untracked-2026-12-14.tgz` | 56 MB | new files, incl. 3 doctors and `gift-page.html` |

Copies are also in `~/Downloads/` on the owner's Mac.

**The new stack installs beside the old one**, never over it:

```
/var/www/nouvelage           the live site      ← do not touch
/var/www/nouvelage-website   the new stack      ← all work happens here
```

`nouvelage.clinic` keeps being served by the old stack until someone edits
nginx deliberately. That is the last step, and it is not yours to take
without the owner saying so.

**Do not edit nginx** until §6.

---

## 2. What is already done

The repository is **`error-team-yv/Nouvelage-Website`**, branch `main`.
A mirror lives at `minanagy-sys/Nouvelage-Supabase`, branch
`claude/nouvelage-supabase-version-rkcnu0`.

- Angular 18 + SSR frontend, Express + MySQL 8.4 backend
- The two features that existed **only** as uncommitted patches on the live
  server are ported and tested: the Odoo CRM lead push, and the prize wheel
- `.github/workflows/deploy.yml` builds and publishes a `release` branch
- `deploy/bootstrap-droplet.sh` prepares the droplet in one run
- `deploy/pull-deploy.sh` + a systemd timer deploy it from the droplet side

Nothing has been installed on the droplet yet. That is the work.

---

## 3. How deployment works

Pull-based, deliberately. GitHub holds **no** credential that can reach the
droplet, and the droplet's key is read-only.

```
push to main
   └─> Actions: build Angular + assemble  ──> force-push to `release` branch
                                                      │
droplet timer (every 2 min) ──> git fetch release ────┘
   └─> npm ci --omit=dev ──> setup-db + migrate ──> restart ──> health check
```

The droplet never compiles. Ten other apps share that machine's memory
(61% used, 40% swap at last look); an Angular build competing with them is
how unrelated sites start getting OOM-killed.

---

## 4. Run the bootstrap

```bash
cd ~/nouvelage-deploy          # a clone of error-team-yv/Nouvelage-Website
scp deploy/bootstrap-droplet.sh root@178.62.247.56:/root/
ssh -t root@178.62.247.56 'bash /root/bootstrap-droplet.sh'
```

`ssh -t` matters: the script asks two questions and needs a terminal. Without
it the script notices and stops cleanly rather than hanging, but you will
just have to run it again.

It does seven things, and it is idempotent — re-running after a failure
picks up where it stopped.

| | | Watch out for |
|---|---|---|
| 1 | Node 22 | **Asks first.** Ten other apps share the system node; this upgrades it for all of them. Answer `y` only if that is acceptable. |
| 2 | MySQL 8.4 container, `127.0.0.1:3307` | Separate from the unrelated MySQL already on the box. Not reachable from the internet. |
| 3 | Carries secrets over from the live process | See below — this is the one that can go quietly wrong. |
| 4 | `/var/www/nouvelage-website` + `.env` | Never overwritten by a deployment. |
| 5 | `nouvelage-api` + `nouvelage-ssr` units | Enabled, not started — no code yet. |
| 6 | Read-only deploy key | Prints a **public** key. Add it at Settings → Deploy keys, write access **unchecked**. |
| 7 | `nouvelage-deploy.timer` | Checks for a new build every two minutes. |

### Step 3 is the one to get right

The prize wheel signs each customer's personal `/g/<token>` link with
`GIFT_SECRET`. **Links are already in customers' hands.** The token
derivation in this repo is byte-identical to the live one, so those links
keep working — but only if the same secret is carried over. Generate a new
one and every link already sent becomes `bad_link`.

The script reads it, and the Odoo credentials, straight out of the running
process:

```bash
tr '\0' '\n' < /proc/$(pgrep -f 'node .*upload-server.js' | head -1)/environ \
  | grep -E '^(GIFT_SECRET|GIFT_ADMIN_KEY|ODOO_|WHEEL_ODDS)'
```

If that comes back empty the script says so and leaves both features off,
which is correct: off is recoverable, a wrong secret is not. Find the values
before going further — check `3_gift_patch.sh` and `1_server_patch.sh` in
`/var/www/nouvelage/`, or a pm2 ecosystem file.

**Never paste these values into a chat, an issue, or a commit.**

---

## 5. After the first deployment lands

Watch it arrive:

```bash
ssh root@178.62.247.56 'journalctl -u nouvelage-deploy -f'
```

Then three things the deployment deliberately does not do.

### 5.1 Media

Images live on disk, not in the database, and deployments leave them alone.

```bash
rsync -a /var/www/nouvelage/public/assets/img/media-library/ \
         /var/www/nouvelage-website/frontend/dist/nouvelage-angular/browser/assets/img/media-library/
chown -R www-data:www-data /var/www/nouvelage-website/frontend/dist
```

This is also how the four doctors missing from git arrive —
`merna-ashraf`, `hossam-shehab`, `mai-soffar`, `mirna-abdelkader`. Their
photos are already on that machine.

### 5.2 Content

`backend/scripts/export-live-to-mysql.js` reads the public Supabase API and
writes a SQL file. It covers `page_content`, `doctors`, `services`,
`bundles`, `blog_posts`, `media_library`, `branches`.

**It does not cover `bookings`, `contact_submissions` or `settings`** — the
anon role cannot read them. Those need the `pg_dump` route in `MIGRATION.md`,
against the Supabase Postgres container (`nouvelage-supabase-db-1`). A
migration that silently drops the booking history is not finished.

### 5.3 Admin account

```bash
cd /var/www/nouvelage-website/backend
ADMIN_EMAIL=admin@nouvelage.com ADMIN_PASSWORD='<10+ chars>' npm run create-admin
```

`admin@nouvelage.com` is the single account that exists on the live Supabase
stack (created 19 Jul 2026). Matching it keeps one login across the switch.
Passwords are bcrypt-hashed and cannot be read back, only reset.

---

## 6. Test, then cut over

**Do not point `nouvelage.clinic` anywhere until a staging hostname is
clean.** Use `deploy/nginx.conf.example` with a spare name such as
`new.nouvelage.clinic`, leaving the live block alone, and check:

- [ ] homepage renders server-side (`curl` it — content, not an empty shell)
- [ ] a service popup shows its doctors and gallery
- [ ] a doctor profile with before/after cases
- [ ] the booking form writes to MySQL **and** creates a lead in Odoo
- [ ] admin login, and an edit that appears on the site
- [ ] **one real `/g/<token>` link already sent to a customer**

That last one is the single check that cannot be done after cutover.

Cutover is one edit: change the live `server_name` block to proxy to
`127.0.0.1:4200` as in the example config, `nginx -t`, then
`systemctl reload nginx`. Keep `/var/www/nouvelage` untouched for a week —
reverting is then one nginx edit, not a restore.

---

## 7. If something is wrong

```bash
journalctl -u nouvelage-api -n 50      # API
journalctl -u nouvelage-ssr -n 50      # renderer
journalctl -u nouvelage-deploy -n 50   # deployments
docker logs nouvelage-mysql --tail 50  # database
systemctl start nouvelage-deploy       # force a check now
```

A failed deployment leaves the previous build running: `pull-deploy.sh`
restarts only after a successful install and migration, and fails the run if
either service stops answering within 60 seconds.

**Known gaps, inherited and not caused by this work** — all four exist on
the live site today and were verified against the original commit:

1. The booking form has 40 hard-coded `<option>` values for branches,
   doctors and treatments, and no appointment date or time field at all.
2. Doctors are joined to cases by **name string**, not id. The booking
   dropdown lists 14 names and the cases map 15; **only 5 match exactly**
   (`Dr. Randa EL Aguizy` vs `Dr. Randa El Aguizy`).
3. Before/after cases come from a static `assets/cases-data.json`.
4. Every case card reads "SKIN" — `getCategoryFromBodypart()` returns a
   constant.

Fixing these is a separate piece of work; `docs/API-CONTRACT-SIMPLE.md` is
the contract written for it.
