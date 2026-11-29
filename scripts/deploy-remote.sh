#!/usr/bin/env bash
#
# Server-side helper for scripts/deploy.sh (CipherCast, Docker Compose + Caddy).
#
# NOT run on its own: deploy.sh pipes it over SSH to `bash -s --` after a preamble
# of validated `export NAME=value` lines. Config travels on stdin, never argv.
#
#   bash -s -- <subcommand> [args...]
#
# Layout under $APP_ROOT:
#
#   current -> releases/<release-id>      atomic symlink, the live release
#   releases/<id>/                        code only (immutable once finalized)
#   releases/<id>.partial/                upload in progress / interrupted
#   shared/.env                           production env (mode 600), linked into every release
#   shared/voice-models/                  Kokoro models, linked to <release>/voice/models
#   shared/backups/                       pre-deploy database dumps
#   shared/state/{previous,last_good}     rollback bookkeeping
#   deploy.lock/                          mkdir lock + owner/timestamp
#
# All releases share ONE compose project (COMPOSE_PROJECT_NAME), so the named
# volumes (pgdata, studio-data, n8n-data, caddy-data) survive every deploy.
#
# Subcommands print KEY=value lines on stdout and human text on stderr.
# Secrets are never echoed.
#
# shellcheck disable=SC2016,SC2086,SC2012,SC2115  # $b is intentionally unquoted (may be empty); ids are validated
set -Eeuo pipefail

: "${APP_ROOT:?APP_ROOT is required}"
if [[ -d "$APP_ROOT" ]]; then APP_ROOT="$(cd "$APP_ROOT" && pwd -P)"; fi
PROJECT="${PROJECT:-ciphercast}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
LOCK_TTL="${LOCK_TTL:-3600}"
HEALTH_SLEEP="${HEALTH_SLEEP:-5}"
export COMPOSE_PROJECT_NAME="$PROJECT"   # also picks up infrastructure/scripts/ensure_n8n_db.sh

RELEASES="$APP_ROOT/releases"
SHARED="$APP_ROOT/shared"
STATE="$SHARED/state"
BACKUPS="$SHARED/backups"
CURRENT="$APP_ROOT/current"
LOCK="$APP_ROOT/deploy.lock"
ENV_LIVE="$SHARED/.env"
SERVICES_UP="backend frontend caddy"

say()  { printf '  %s\n' "$*" >&2; }
fail() { printf 'remote: %s\n' "$*" >&2; exit 1; }

validate_config() {
  [[ "$APP_ROOT" =~ ^/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$ && "$APP_ROOT" != *..* ]] \
    || fail "APP_ROOT must be an absolute path of at least two safe components"
  [[ "$PROJECT" =~ ^[a-z0-9][a-z0-9_-]{0,40}$ ]] || fail "invalid compose project name"
  [[ "$KEEP_RELEASES" =~ ^[0-9]{1,2}$ && "$KEEP_RELEASES" -ge 2 ]] || fail "KEEP_RELEASES must be >= 2"
}

valid_id() { [[ "${1:-}" =~ ^[0-9]{8}T[0-9]{6}Z-[a-f0-9]{6,12}$ ]]; }
need_id()  { valid_id "${1:-}" || fail "invalid release id"; }
inside()   { [[ -n "${1:-}" && "$1" == "$2"/* && "$1" != *..* ]]; }
now()      { date -u +%s; }
sha256_c() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

atomic_symlink() { # <target> <link>
  local tmp="$2.new.$$"
  ln -s "$1" "$tmp"
  mv -T "$tmp" "$2" 2>/dev/null || { rm -f "$tmp"; ln -sfn "$1" "$2"; }
}

redact() {
  sed -E \
    -e 's#(postgres(ql)?(\+[a-z0-9]+)?|rediss?|amqp)://[^@/[:space:]]*@#\1://***@#g' \
    -e 's/(sk-ant-)[A-Za-z0-9_-]+/\1***/g' \
    -e 's/(eyJ[A-Za-z0-9_-]{10})[A-Za-z0-9._-]+/\1***/g' \
    -e 's/((secret|password|passwd|token|api[_-]?key|authorization)["'\'' ]*[:=]["'\'' ]*)[^ ,"}'\'']+/\1***/Ig'
}

# docker compose against a given release directory
dc() { # dc <release-dir> <args...>
  local dir="$1"; shift
  (cd "$dir" && docker compose -f infrastructure/docker-compose.yml -f infrastructure/docker-compose.prod.yml \
      --env-file .env --profile full "$@")
}

env_get() { local v; v="$(sed -n "s/^$1=//p" "$ENV_LIVE" | tail -n1)"; v="${v%%[[:space:]]#*}"; v="${v%\"}"; v="${v#\"}"; printf '%s' "$v"; }

# ── Locking ──────────────────────────────────────────────────────────────────
cmd_lock_acquire() { # <token> [force]
  local token="${1:?token}" force="${2:-}"
  [[ -d "$APP_ROOT" ]] || fail "APP_ROOT does not exist: run with --provision first, or create it"
  [[ "$force" == "force" ]] && rm -rf "$LOCK"
  if mkdir "$LOCK" 2>/dev/null; then
    printf '%s\n' "$token" > "$LOCK/token"; printf '%s\n' "$(now)" > "$LOCK/since"
    return 0
  fi
  local since age holder
  since="$(cat "$LOCK/since" 2>/dev/null || echo 0)"; holder="$(cat "$LOCK/token" 2>/dev/null || echo unknown)"
  age=$(( $(now) - since ))
  say "another deployment holds the lock (token $holder, ${age}s old)"
  (( age > LOCK_TTL )) && say "older than ${LOCK_TTL}s, probably stale; if nothing is deploying re-run with --force-unlock"
  exit 75
}

cmd_lock_release() {
  [[ -d "$LOCK" ]] || return 0
  if [[ "$(cat "$LOCK/token" 2>/dev/null || true)" == "${1:?token}" ]]; then rm -rf "$LOCK"
  else say "lock is owned by someone else; not releasing it"; fi
}

# ── Preflight / layout ───────────────────────────────────────────────────────
cmd_preflight() {
  validate_config
  [[ -d "$APP_ROOT" && -w "$APP_ROOT" ]] || fail "APP_ROOT missing or not writable by $(id -un) (run with --provision)"
  local t; for t in docker curl rsync; do command -v "$t" >/dev/null 2>&1 || fail "$t is not installed (run with --provision)"; done
  docker info >/dev/null 2>&1 || fail "cannot talk to the Docker daemon (is $(id -un) in the docker group?)"
  local v maj min
  v="$(docker compose version --short 2>/dev/null || true)"; v="${v#v}"
  maj="${v%%.*}"; min="${v#*.}"; min="${min%%.*}"
  [[ "$maj" =~ ^[0-9]+$ && "$min" =~ ^[0-9]+$ ]] || fail "docker compose plugin not found"
  (( maj > 2 || (maj == 2 && min >= 24) )) || fail "docker compose $v is too old (need >= 2.24 for !reset)"
  local free_kb; free_kb="$(df -Pk "$APP_ROOT" | awk 'NR==2{print $4}')"
  [[ "${free_kb:-0}" -ge 5242880 ]] || fail "less than 5GB free under $APP_ROOT (image builds need room)"
  echo "COMPOSE=$v"
}

cmd_layout() {
  validate_config
  umask 077; mkdir -p "$SHARED" "$STATE" "$BACKUPS" "$SHARED/voice-models"
  umask 027; mkdir -p "$RELEASES"
  chmod 700 "$SHARED" "$STATE" "$BACKUPS"
}

# The shared env must exist (secrets are generated on the server) and be filled in.
cmd_env_check() {
  validate_config
  [[ -s "$ENV_LIVE" ]] || fail "$ENV_LIVE is missing. Create it from .env.example on the server (docs/deploy-vps.md step 3), or deploy with --push-env"
  chmod 600 "$ENV_LIVE"
  local k v bad=0
  for k in DOMAIN SECRET_KEY SERVICE_TOKEN POSTGRES_PASSWORD N8N_ENCRYPTION_KEY; do
    v="$(env_get "$k")"
    case "$v" in ""|*generate-with*|*change-me*|*CHANGE_ME*|example.com|*.example.com) say "$k is missing or still a placeholder"; bad=1 ;; esac
  done
  v="$(env_get SECRET_KEY)"; (( ${#v} >= 32 )) || { say "SECRET_KEY must be at least 32 characters"; bad=1; }
  v="$(env_get LLM_PROVIDER)"; [[ -n "$v" && "$v" != "mock" ]] || { say "LLM_PROVIDER must be a real provider (production rejects mock)"; bad=1; }
  v="$(env_get LLM_FALLBACK_PROVIDER)"; [[ "$v" != "mock" ]] || { say "LLM_FALLBACK_PROVIDER must not be mock"; bad=1; }
  (( bad )) && fail "fix $ENV_LIVE and re-run"
  echo "DOMAIN=$(env_get DOMAIN)"
}

cmd_env_install() { # <id>   uploaded copy -> shared/.env (only with --push-env)
  validate_config; need_id "${1:-}"
  local inc="$SHARED/.env.incoming"
  [[ -s "$inc" ]] || fail "no uploaded env file"
  chmod 600 "$inc"
  if [[ -f "$ENV_LIVE" ]] && cmp -s "$inc" "$ENV_LIVE"; then rm -f "$inc"; echo "ENV_CHANGED=0"; return 0; fi
  if [[ -f "$ENV_LIVE" ]]; then cp -p "$ENV_LIVE" "$STATE/env.before.$1"; chmod 600 "$STATE/env.before.$1"; fi
  mv "$inc" "$ENV_LIVE"; chmod 600 "$ENV_LIVE"
  echo "ENV_CHANGED=1"
}

cmd_env_restore() { # <id>
  validate_config; need_id "${1:-}"
  if [[ -f "$STATE/env.before.$1" ]]; then cp -p "$STATE/env.before.$1" "$ENV_LIVE"; chmod 600 "$ENV_LIVE"; say "restored the previous env file"; fi
  return 0
}

cmd_voice_check() {
  validate_config
  if [[ "$(env_get VOICE_PROVIDER)" == "kokoro" ]]; then
    [[ -s "$SHARED/voice-models/kokoro/kokoro-v1.0.onnx" && -s "$SHARED/voice-models/kokoro/voices-v1.0.bin" ]] \
      || fail "VOICE_PROVIDER=kokoro but the models are missing in $SHARED/voice-models/kokoro/ (kokoro-v1.0.onnx, voices-v1.0.bin; see docs/deploy-vps.md step 2)"
  fi
}

# Print the known-good release we could roll back to, or "none". It only counts if it runs now.
cmd_baseline() {
  local dir="none"
  if [[ -L "$CURRENT" ]]; then
    dir="$(readlink -f "$CURRENT" 2>/dev/null || true)"
    [[ -f "$dir/infrastructure/docker-compose.prod.yml" ]] || dir="none"
  fi
  if [[ "$dir" != "none" ]] && ! check_services "$dir" >/dev/null 2>&1; then
    say "existing deployment at $dir is not healthy; it will not be treated as a rollback target"
    dir="none"
  fi
  echo "BASELINE=$dir"
}

# ── Release upload ───────────────────────────────────────────────────────────
cmd_release_prepare() {
  validate_config; need_id "${1:-}"
  local p="$RELEASES/$1.partial"
  inside "$p" "$RELEASES" || fail "bad release path"
  [[ ! -e "$RELEASES/$1" ]] || fail "release $1 already exists"
  rm -rf "$p"; mkdir -p "$p"
}

cmd_release_finalize() {
  validate_config; need_id "${1:-}"
  local p="$RELEASES/$1.partial" f
  [[ -d "$p" ]] || fail "no uploaded artifact for release $1 (upload interrupted?)"
  for f in backend/Dockerfile infrastructure/Dockerfile.backend-prod infrastructure/docker-compose.yml \
           infrastructure/docker-compose.prod.yml infrastructure/caddy/Caddyfile frontend/Dockerfile MANIFEST.sha256; do
    [[ -s "$p/$f" ]] || fail "artifact is incomplete: $f is missing or empty"
  done
  (cd "$p" && sha256_c -c MANIFEST.sha256 >/dev/null 2>&1) || fail "artifact checksum mismatch (corrupt or truncated upload)"
  # link the shared, per-server pieces into the release
  ln -s ../../shared/.env "$p/.env"
  mkdir -p "$p/voice"; rm -rf "$p/voice/models"; ln -s ../../../shared/voice-models "$p/voice/models"
  mv "$p" "$RELEASES/$1"
  [[ -s "$RELEASES/$1/.env" ]] || { rm -rf "$RELEASES/$1"; fail "shared env link does not resolve (create $ENV_LIVE first)"; }
  echo "RELEASE_DIR=$RELEASES/$1"
}

# ── Build, backup ────────────────────────────────────────────────────────────
cmd_build() { # <id>   build images with the new code; nothing running is touched
  validate_config; need_id "${1:-}"
  say "docker compose build (first build takes several minutes)"
  dc "$RELEASES/$1" build >&2
  dc "$RELEASES/$1" config -q >&2 || fail "compose config is invalid"
}

# Migrations (alembic upgrade head, run on backend start) are forward-only: dump first.
cmd_db_backup() { # <id>
  validate_config; need_id "${1:-}"
  local cur; cur="$(readlink -f "$CURRENT" 2>/dev/null || true)"
  if [[ -z "$cur" ]] || ! dc "$cur" ps -q postgres 2>/dev/null | grep -q .; then
    say "no running Postgres; nothing to back up (first deploy)"; echo "DB_BACKUP=none"; return 0
  fi
  local out="$BACKUPS/pre_$1.sql.gz"
  umask 077
  dc "$cur" exec -T postgres pg_dump -U studio --clean --if-exists cyber_studio | gzip > "$out"
  [[ -s "$out" ]] || { rm -f "$out"; fail "database backup is empty"; }
  gzip -t "$out" || fail "database backup is corrupt"
  say "database backed up to $out"
  ls -t "$BACKUPS"/pre_*.sql.gz 2>/dev/null | tail -n +11 | xargs -r rm -f
  echo "DB_BACKUP=$out"
}

# ── Activation ───────────────────────────────────────────────────────────────
cmd_activate() { # <id>
  validate_config; need_id "${1:-}"
  local target="$RELEASES/$1" prev=""
  [[ -f "$target/infrastructure/docker-compose.prod.yml" && -L "$target/.env" ]] || fail "release $1 is not runnable"
  if [[ -L "$CURRENT" ]]; then prev="$(readlink -f "$CURRENT" 2>/dev/null || true)"; fi
  if [[ -n "$prev" && "$prev" == "$RELEASES"/* ]]; then printf '%s\n' "$prev" > "$STATE/previous"; fi
  atomic_symlink "$target" "$CURRENT"
  echo "ACTIVE=$target"
}

cmd_activate_dir() { # <dir>   (rollback)
  validate_config
  local dir; dir="$(cd "${1:?dir}" 2>/dev/null && pwd -P)" || fail "target directory does not exist"
  inside "$dir" "$RELEASES" || fail "refusing to activate a path outside $RELEASES"
  [[ -f "$dir/infrastructure/docker-compose.prod.yml" && -L "$dir/.env" ]] || fail "target release is not runnable"
  atomic_symlink "$dir" "$CURRENT"
  echo "ACTIVE=$dir"
}

# Recreate the stack from <dir>: Postgres first (+ the n8n database), then everything.
cmd_stack_up() { # <dir> [--build]
  validate_config
  local dir; dir="$(cd "${1:?dir}" && pwd -P)"; inside "$dir" "$RELEASES" || fail "bad release dir"
  local b="${2:-}"
  dc "$dir" up -d $b --remove-orphans postgres >&2
  (cd "$dir" && ./infrastructure/scripts/ensure_n8n_db.sh) >&2
  dc "$dir" up -d $b --remove-orphans >&2
}

# backend/frontend/caddy running and healthy (where a healthcheck exists), not crash-looping.
check_services() { # <dir>
  local dir="$1" s id st h r bad=0
  for s in $SERVICES_UP; do
    id="$(dc "$dir" ps -q "$s" 2>/dev/null | head -n1)"
    if [[ -z "$id" ]]; then echo "$s=missing"; bad=1; continue; fi
    st="$(docker inspect -f '{{.State.Status}}' "$id" 2>/dev/null || echo unknown)"
    h="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id" 2>/dev/null || echo unknown)"
    r="$(docker inspect -f '{{.RestartCount}}' "$id" 2>/dev/null || echo 0)"
    echo "$s=$st/$h/restarts:$r"
    [[ "$st" == "running" && ( "$h" == "healthy" || "$h" == "none" ) ]] || bad=1
    (( r > 2 )) && bad=1
  done
  return "$bad"
}

cmd_verify_process() { # <expected-dir>   the containers must come from this release
  validate_config
  local want id lbl; want="$(readlink -f "${1:?dir}")"
  id="$(dc "$want" ps -q backend | head -n1)"; [[ -n "$id" ]] || fail "backend container is missing"
  lbl="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$id" 2>/dev/null || true)"
  lbl="$(readlink -f "$lbl" 2>/dev/null || echo "$lbl")"
  echo "WORKDIR=$lbl"
  [[ "$lbl" == "$want/infrastructure" || "$lbl" == "$want" ]] || fail "backend runs from $lbl, not the expected $want"
}

cmd_health_local() { # <dir> [tries]   container health, then the API through Caddy on loopback
  validate_config
  local dir="${1:?dir}" tries="${2:-24}" i out="" domain code="000"
  domain="$(env_get DOMAIN)"
  for ((i = 1; i <= tries; i++)); do
    if out="$(check_services "$dir" 2>&1)"; then
      code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 -k --resolve "$domain:443:127.0.0.1" "https://$domain/api/health" 2>/dev/null || true)"
      code="${code:-000}"
      if [[ "$code" == "200" ]]; then printf '%s\n' "$out"; echo "HTTP=$code"; return 0; fi
    fi
    sleep "$HEALTH_SLEEP"
  done
  printf '%s\n' "$out"; echo "HTTP=$code"
  say "health check failed (last HTTP $code via Caddy)"
  dc "$dir" logs --tail=40 backend 2>&1 | redact >&2 || true
  exit 1
}

# ── Commit + retention ───────────────────────────────────────────────────────
cmd_commit() {
  validate_config; need_id "${1:-}"
  printf '%s\n' "$RELEASES/$1" > "$STATE/last_good"
  prune "$1"
}

prune() {
  local keep="$KEEP_RELEASES" d n=0 cur lg prev
  cur="$(readlink -f "$CURRENT" 2>/dev/null || true)"
  lg="$(cat "$STATE/last_good" 2>/dev/null || true)"; prev="$(cat "$STATE/previous" 2>/dev/null || true)"
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    n=$((n + 1)); (( n <= keep )) && continue
    [[ "$d" == "$cur" || "$d" == "$lg" || "$d" == "$prev" || "$d" == "$RELEASES/${1:-}" ]] && continue
    inside "$d" "$RELEASES" || continue
    say "pruning old release $(basename "$d")"; rm -rf "$d"
  done < <(find "$RELEASES" -mindepth 1 -maxdepth 1 -type d ! -name '*.partial' | sort -r)
  find "$RELEASES" -mindepth 1 -maxdepth 1 -type d -name '*.partial' ! -name "${1:-none}.partial" -mtime +1 -exec rm -rf {} + 2>/dev/null || true
  # Dangling images / old build cache only. Volumes are never touched.
  docker image prune -f >/dev/null 2>&1 || true
  docker builder prune -f --filter 'until=168h' >/dev/null 2>&1 || true
}

cmd_current() {
  validate_config
  if [[ -L "$CURRENT" ]]; then echo "CURRENT=$(readlink -f "$CURRENT")"; else echo "CURRENT=none"; fi
}

cmd_rollback_target() {
  validate_config
  local prev cur; cur="$(readlink -f "$CURRENT" 2>/dev/null || true)"; prev="$(cat "$STATE/previous" 2>/dev/null || true)"
  if [[ -n "$prev" && "$prev" != "$cur" && -f "$prev/infrastructure/docker-compose.prod.yml" ]]; then echo "PREVIOUS=$prev"; else echo "PREVIOUS=none"; fi
}

cmd_record_rollback() { # <from-dir>
  validate_config
  if inside "${1:-}" "$RELEASES"; then printf '%s\n' "$1" > "$STATE/previous"; fi
  local cur; cur="$(readlink -f "$CURRENT" 2>/dev/null || true)"
  if [[ -n "$cur" ]]; then printf '%s\n' "$cur" > "$STATE/last_good"; fi
  return 0
}

cmd_logs() {
  local cur; cur="$(readlink -f "$CURRENT" 2>/dev/null || true)"
  if [[ -n "$cur" ]]; then dc "$cur" logs --tail="${1:-60}" backend frontend caddy 2>&1 | redact || true; fi
}

# ── Provisioning (idempotent, opt-in via --provision) ────────────────────────
cmd_provision() {
  validate_config
  [[ "$(id -u)" -eq 0 ]] || fail "provisioning needs root"
  # shellcheck disable=SC1091
  . /etc/os-release 2>/dev/null || fail "cannot read /etc/os-release"
  [[ "${ID:-}" =~ ^(ubuntu|debian)$ ]] || fail "unsupported OS (${PRETTY_NAME:-unknown}); Ubuntu 22.04/24.04 or Debian 12"
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
  say "apt packages"
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates rsync git make >/dev/null

  if [[ "$(awk '/SwapTotal/{print $2}' /proc/meminfo)" -lt 524288 && ! -e /swapfile ]]; then
    say "creating 4G swap (FFmpeg + image builds can exhaust RAM)"
    fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
    grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi

  if ! command -v docker >/dev/null 2>&1; then
    say "installing Docker (executes get.docker.com's script as root)"
    curl -fsSL https://get.docker.com | sh >/dev/null
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
  docker compose version >/dev/null 2>&1 || fail "docker compose plugin missing after install"

  mkdir -p "$APP_ROOT"
  if [[ "${FIREWALL:-0}" == "1" ]]; then
    command -v ufw >/dev/null 2>&1 || apt-get install -y -qq ufw >/dev/null
    local sshport; sshport="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}')"; sshport="${sshport:-22}"
    ufw allow "$sshport/tcp" >/dev/null; ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
    ufw status | grep -q '^Status: active' || ufw --force enable >/dev/null
    say "ufw: ssh ($sshport), 80, 443 open; 5432/8000/3000/5678 stay closed"
  else
    say "firewall untouched (pass --firewall to manage UFW)"
  fi
  say "provisioning finished. Next: create $ENV_LIVE and the Kokoro models (docs/deploy-vps.md)"
}

main() {
  local sub="${1:-}"; shift || true
  [[ "$sub" =~ ^[a-z0-9_]+$ ]] || fail "no subcommand"
  declare -F "cmd_$sub" >/dev/null 2>&1 || fail "unknown subcommand: $sub"
  validate_config
  "cmd_$sub" "$@"
}

main "$@"
