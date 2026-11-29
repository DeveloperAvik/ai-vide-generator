# Deploying to a Linux VPS

Single-server setup: Caddy (automatic HTTPS) → Next.js dashboard + FastAPI → PostgreSQL, with n8n alongside.
**Status: written but not yet run on a real VPS.** The compose file validates (`docker compose config`), but Linux and the Docker path
are listed as untested in the README. Do a test run before relying on it, and expect small fixes.

## What you need
- Ubuntu 22.04/24.04 (or Debian 12) VPS: **4 vCPU / 8 GB RAM / 60+ GB disk** for the FFmpeg renderer; more RAM and CPU if you enable Remotion. Add 4 GB swap.
- A domain with an **A record** pointing at the VPS IP (Caddy needs this to get a certificate).
- A **real LLM**: `APP_ENV=production` rejects `LLM_PROVIDER=mock`. Use `anthropic` (API key) or `ollama` (needs a much bigger server or a GPU).

## Files
| File | Purpose |
|---|---|
| `infrastructure/docker-compose.prod.yml` | Override: production mode, no published DB/API/frontend ports, restart policies, Caddy |
| `infrastructure/caddy/Caddyfile` | `/api/*` → backend, everything else → frontend, TLS, 520 MB upload limit |
| `infrastructure/Dockerfile.backend-prod` | Backend image **plus Kokoro TTS** (the stock image lacks `kokoro-onnx`) |
| `make prod-up / prod-down / prod-logs` | Wrappers around both compose files |

## 1. Prepare the server
```bash
ssh root@<vps-ip>
adduser studio && usermod -aG sudo studio        # then work as that user
curl -fsSL https://get.docker.com | sh && usermod -aG docker studio
apt-get install -y make git ufw
ufw allow OpenSSH && ufw allow 80,443/tcp && ufw enable   # do NOT open 5432, 8000, 3000 or 5678
```
Log out and back in as `studio` so the docker group applies. Check `docker compose version` is **2.24 or newer**.

## 2. Get the code and the voice models
```bash
git clone <your-repo-url> ciphercast && cd ciphercast     # or rsync the project from your Mac (exclude .env, .venv, node_modules, storage)
mkdir -p voice/models/kokoro && cd voice/models/kokoro
curl -LO https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx
curl -LO https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin
cd ../../..
```
These are mounted read-only into the backend container, never baked into the image.

## 3. Create `.env` on the server
Generate fresh secrets here. Do **not** copy the `.env` from your Mac.
```bash
cp .env.example .env
sed -i "s|^SECRET_KEY=.*|SECRET_KEY=$(openssl rand -hex 32)|; \
        s|^SERVICE_TOKEN=.*|SERVICE_TOKEN=$(openssl rand -hex 32)|; \
        s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$(openssl rand -hex 24)|; \
        s|^N8N_ENCRYPTION_KEY=.*|N8N_ENCRYPTION_KEY=$(openssl rand -hex 16)|" .env
chmod 600 .env
```
Then edit `.env` and set:
```
DOMAIN=studio.example.com
FIRST_ADMIN_EMAIL=you@example.com
FIRST_ADMIN_PASSWORD=<a strong password>      # creates the admin on first start; clear it afterwards
LLM_PROVIDER=anthropic
ANTHROPIC_API_KEY=<your key>
VOICE_PROVIDER=kokoro
RENDER_ENGINE=ffmpeg
```
You do not need to edit `DATABASE_URL`, `CORS_ORIGINS`, `APP_ENV` or `YOUTUBE_REDIRECT_URI`: the production override sets them.
Do not set `LLM_FALLBACK_PROVIDER=mock`.

## 4. Start
```bash
make prod-up
```
This builds the images (the first build takes several minutes), starts Postgres, creates the `n8n` database, then starts everything.
Caddy requests the certificate on first start; DNS must already resolve.

## 5. Verify
```bash
make prod-logs                        # look for "Application startup complete" and no RuntimeError
curl -fs https://studio.example.com/api/health
```
Open `https://studio.example.com`, sign in with the admin account, then **remove `FIRST_ADMIN_PASSWORD` from `.env`**.
Run one short lesson end to end before trusting it; it is the only real test of TTS, FFmpeg and storage on Linux.

If the backend exits at startup, the message names the cause: `SECRET_KEY` shorter than 32 characters, mock provider under production, and so on.

## Deploying with `scripts/deploy.sh` (release-based, from your Mac)
After the one-time server prep (steps 1-3 above, but the code lives under `/opt/ciphercast`, not a git clone), push updates with:
```bash
export REMOTE_HOST=studio@<vps-ip>            # user must be in the docker group (or root)
./scripts/deploy.sh --dry-run                 # print the plan
./scripts/deploy.sh --provision --firewall    # first time only: Docker, swap, UFW (needs root)
# on the server: put the real .env at /opt/ciphercast/shared/.env (chmod 600) and the Kokoro models in /opt/ciphercast/shared/voice-models/kokoro/
./scripts/deploy.sh                           # or: make deploy
./scripts/deploy.sh --rollback                # previous known-good release (or: --rollback <release-id>)
```
Each run stages the git file list (never `.env`, models or storage), uploads it to `releases/<id>/`, builds the images **while the old release keeps
serving**, takes a `pg_dump` into `shared/backups/pre_<id>.sql.gz`, switches the `current` symlink, recreates the stack and health-checks it
(containers, then `/api/health` through Caddy). An unhealthy release is rolled back automatically (exit 10; 11 = rollback failed; 12 = no previous
release). All releases share one compose project (`ciphercast`), so `pgdata`, `studio-data`, `n8n-data` and `caddy-data` survive every deploy.
`--push-env` uploads a local `.env.production` instead of keeping the server's own. `scripts/backup-prod.sh` and `make prod-*` still work when run from
`/opt/ciphercast/current` (they use the same project name via `COMPOSE_PROJECT_NAME=ciphercast`).

**Rollback limits:** code and images go back, the database does not. Alembic migrations run on backend start and are forward-only, so a rollback across a
destructive migration needs `scripts/restore-prod.sh` with the pre-deploy dump. If a deploy fails before activation nothing live changed.
The git tree must be clean unless you pass `--allow-dirty`. This path has not been run against a real VPS yet; do a first deploy on a throwaway server.

## n8n
n8n is bound to `127.0.0.1:5678` on purpose and is not exposed publicly. Reach it with a tunnel from your laptop:
```bash
ssh -L 5678:localhost:5678 studio@<vps-ip>      # then open http://localhost:5678
```
On first visit it asks you to create the owner account. Workflows reach the API at `http://backend:8000` on the Docker network.
Import them with `make n8n-import`. See [N8N_SETUP.md](N8N_SETUP.md).

## YouTube upload
Add `https://studio.example.com/api/youtube/oauth/callback` as an authorised redirect URI in your Google Cloud OAuth client, and mount the
client-secrets JSON into the backend (add a read-only volume and set `YOUTUBE_CLIENT_SECRETS`). See [YOUTUBE_SETUP.md](YOUTUBE_SETUP.md).
Not covered here: this path has not been tested on the VPS.

## Operations
| Task | Command |
|---|---|
| Logs | `make prod-logs` |
| Status | `docker compose -f infrastructure/docker-compose.yml -f infrastructure/docker-compose.prod.yml --profile full ps` |
| Update | `git pull && make prod-up` (migrations run automatically on backend start) |
| Stop (data kept) | `make prod-down` |
| Backup | `scripts/backup-prod.sh` (dumps both databases and the `studio-data` volume to `backups/`, keeps the newest 14) |
| Restore a DB | `scripts/restore-prod.sh backups/db_cyber_studio_<stamp>.sql.gz` (asks for confirmation; overwrites) |

Schedule the backup and copy the files off the server (rsync/rclone to another machine or object storage):
```bash
( crontab -l 2>/dev/null; echo '15 3 * * * cd $HOME/ciphercast && scripts/backup-prod.sh >> backups/cron.log 2>&1' ) | crontab -
```
Test a restore at least once on a scratch server. `scripts/backup.sh` is for the Mac setup only.
Volumes (`pgdata`, `studio-data`, `n8n-data`, `caddy-data`) survive `make prod-down` and rebuilds; `docker compose down -v` deletes them.

## Production hardening already in place
- The backend runs with `--proxy-headers`, so per-IP rate limiting and the login brute-force limit see the real client address behind Caddy (without this, all users would share one bucket and could lock each other out of login).
- Container logs are rotated (10 MB x 5 per service). Caddy starts only after the backend and frontend report healthy.
- CI validates the production compose file and builds the production image (job `deploy-config`).

## Known limits
- Changing the domain means rebuilding the frontend (`NEXT_PUBLIC_API_URL` is baked in at build time): `make prod-up` does it.
- The dashboard stores its JWT in `localStorage` ([security-model.md](security-model.md)). Anyone who can reach the URL can attempt a login; consider
  restricting access by IP in the Caddyfile (`@blocked not remote_ip …` → `respond 403`) or putting the host behind a VPN such as Tailscale.
- `macos_say` and the `mock` LLM are unavailable in production by design.
- The Remotion renderer is not set up in the production image (the `video-engine` is not copied in); use `RENDER_ENGINE=ffmpeg`.
- Remotion's licence applies if you add it later and your company has more than 3 employees.
