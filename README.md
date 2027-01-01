# Keimelion-Infra

Versioned, reproducible configuration of the Keimelion home server (`milky-way`):
Postgres + API + Back-office + Landing + Web app orchestrated by Docker Compose, restarted
automatically on boot.

This repo contains **no application code** and **no secrets**: it runs the images each app
repo publishes on GHCR and reads its secrets from a local, unversioned `.env`. The server
needs neither the app repos nor a build.

## Prerequisites

- Debian 13 (trixie)
- Docker Engine + Compose plugin, installed from the official Docker repository
  (https://docs.docker.com/engine/install/debian/) — not Debian's `docker.io` package
- User in the `docker` group
- SSH key authorized on the `Keimelion` GitHub organization

## Expected layout on disk

```
~/keimelion-integration/
└── Keimelion-Infra/          ← this repo
    ├── docker-compose.yml
    ├── .env                  ← local secrets (gitignored)
    ├── .env.example
    ├── data/                 ← persistent volumes (gitignored)
    │   ├── postgresql/       ← Postgres 18+ (18/docker/ = PGDATA)
    │   └── uploads/
    ├── secrets/              ← restic password (gitignored, copy in the password manager)
    ├── caddy/
    ├── scripts/              ← scripts/backup/: backup, restore, restore test
    ├── systemd/              ← backup units + timers (installed by scripts/backup/install.sh)
    └── docs/
```

## Initial setup

```bash
cd ~/keimelion-integration
git clone git@github.com:Keimelion/Keimelion-Infra.git

cd Keimelion-Infra
cp .env.example .env
# The deploys, run by the runner user, write the app versions in it
sudo chgrp keimelion-stack .env && chmod 660 .env
# Edit .env: generate POSTGRES_PASSWORD (openssl rand -hex 32),
# JWT_SECRET (openssl rand -base64 48), CORS_ORIGINS and the *_VERSION
# Create data/ dirs with the right ownership BEFORE the first `up` (otherwise Docker
# creates them as root and the API, running as uid 1000, cannot write uploads)
scripts/setup-data-dirs.sh
docker compose up -d
docker compose ps
# Backups: see docs/backup.md "One-time setup"
sudo scripts/backup/install.sh && scripts/backup/init-repos.sh
```

Drizzle migrations are applied automatically when the API starts.
The seed is **never** run automatically (see the runbook).

### Transactional email

The API reads these variables from `.env` (the `api` service loads it through `env_file`):

| Variable | Role |
|---|---|
| `EMAIL_PROVIDER` | Mail adapter used by the API (default: `resend`) |
| `EMAIL_API_KEY` | Provider API key. Secret: never commit or log it |
| `EMAIL_FROM` | Sender address, on `keimelion.app` |
| `LANDING_URL` | Public landing URL the emails link to: `https://keimelion.zalbani.dev` (pre-prod), `https://keimelion.app` (production) |
| `APP_URL` | Public API URL; the email images are served from `APP_URL/assets/mail/*` |

With `NODE_ENV=production`, a send fails and logs an error if `EMAIL_API_KEY` or
`EMAIL_FROM` is empty, and the API refuses to start if `LANDING_URL` is a local URL while
`EMAIL_PROVIDER` is not `log`. Outside production, emails are written to the API log.

### Google sign-in

"Continue with Google" shows in the web app once `.env` holds `GOOGLE_CLIENT_ID` and
`GOOGLE_CLIENT_SECRET`, both or none. They come from the
[Google Auth Platform](https://console.cloud.google.com/auth/overview):

1. **Audience**: user type "External". "Personal" lets in nobody but the account that created the
   project, and cannot be changed afterwards. The app starts in testing: only the accounts listed
   under "Test users" can sign in (100 at most), so add yours. Click "Publish app" before opening
   production to everyone.
2. **Clients**: one client of type "Web application" per stack, with its authorized redirect URI.
   Google shows the secret once, at creation.
   - pre-prod: `https://app.keimelion.zalbani.dev/auth/google/callback`, plus
     `http://localhost:3002/auth/google/callback` to use the same client in local development
   - production: `https://keimelion.app/auth/google/callback`
3. **Branding**: a published app needs the links to its home page, privacy policy
   (`/fr/legal#privacy`) and terms (`/fr/legal#terms`). Google shows its name and logo to visitors
   only after it has verified them, which is optional.

Apply the two values with `docker compose up -d --no-deps api web`.

## Updating

Automatic, through GitHub Actions on the self-hosted runner (health check + rollback):

- **App repos**: a push to `dev` with a green CI run deploys that service to the pre-prod, a
  push to `main` with a green Release run deploys it to the production (reusable workflows of
  this repo, see [docs/release-process.md](docs/release-process.md)).
- **This repo**: every merge on `main` runs `deploy-infra.yml`, which for the pre-prod and
  then the production pulls the stack's checkout, runs `docker compose up -d` (recreates only
  the services whose config changed) and reloads Caddy when its config changed. It refuses
  to run if tracked files were edited by hand on the server. `.env` changes are not in
  git: apply them by hand (`docker compose up -d`).

Manual fallback (runner down): `git pull --ff-only` and `docker compose up -d` for this repo,
and the runbook, "App versions", for an app.

## Public exposure

The stack is reachable at:

- https://keimelion.zalbani.dev           (landing)
- https://admin.keimelion.zalbani.dev     (back-office)
- https://app.keimelion.zalbani.dev       (web app)
- https://api.keimelion.zalbani.dev       (API + `/uploads/*`)

Flow: Cloudflare DNS (CNAME → `backward.zalbani.dev`) → home router (:443 and
:80 forwarded to the NAS) → Synology reverse proxy (TLS, Let's Encrypt
HTTP-01) → `http://192.168.1.102:8080` → Caddy on milky-way. The NAS, DNS
records and reverse-proxy entries are configured outside this repo
(dashboard-managed); see `docs/runbook.md`, "Cloudflare / NAS exposure".

This is the pre-prod. The production runs on `keimelion.app` through Caddy on `:80`, where the web
app takes the place of the landing, see
`docs/runbook.md`, "Production stack".

## Services

| Service   | Host port              | Image                     |
|-----------|------------------------|---------------------------|
| postgres  | 127.0.0.1:5432         | postgres:18.6-alpine      |
| api       | 127.0.0.1:${API_PORT}  | ghcr.io/keimelion/api     |
| back      | 127.0.0.1:${BACK_PORT} | ghcr.io/keimelion/backoffice |
| landing   | 127.0.0.1:${LANDING_PORT}| ghcr.io/keimelion/landing |
| web       | 127.0.0.1:${WEB_PORT}  | ghcr.io/keimelion/web (profile `web`, see `.env.example`) |
| caddy     | 0.0.0.0:8080           | caddy:2-alpine            |

Caddy routes by hostname and stays in plain HTTP. TLS for `*.keimelion.zalbani.dev`
is terminated upstream by the Synology NAS (reverse proxy + Let's Encrypt), which
forwards to `http://192.168.1.102:8080` where Caddy dispatches to `landing:3002`,
`back:3001`, `web:3002` or `api:3000` (+ `/uploads/*` served from `data/uploads`). LAN hostnames
`*.keimelion.local` are kept as a plain-HTTP fallback via `/etc/hosts`.
The debug ports (api/back/landing/web/postgres) are bound to loopback — see the runbook
("Networking & firewall", "Access from a LAN client").

All services use `restart: unless-stopped` and Docker is enabled at boot
(`systemctl is-enabled docker`): a reboot brings everything back up.

## Backups

Postgres, `data/uploads` and `.env` are backed up with restic every 6 hours and before
every deploy, copied to the Synology NAS, and restored into a throwaway Postgres every
week to prove the backups work (Uptime Kuma push monitors alert on a failure or a missing run).
Setup, restore procedures and disaster recovery: [docs/backup.md](docs/backup.md).

## See also

- [docs/runbook.md](docs/runbook.md) — operating procedures
- [docs/backup.md](docs/backup.md) — backup, restore, disaster recovery
- [docs/release-process.md](docs/release-process.md) — CI, release & deploy
