#!/usr/bin/env bash
#
# Release-based deployment of CipherCast to a Linux VPS (Docker Compose + Caddy).
#
# Each deploy uploads the source tree (checksummed) into a NEW release directory,
# builds the images there while the old release keeps serving, takes a database
# dump, then switches the `current` symlink, recreates the stack and health-checks
# it. If the new release is unhealthy the previous one is brought back
# automatically. Named volumes (database, videos, n8n, TLS certs) are never
# touched by a deploy.
#
# Usage:
#   REMOTE_HOST=studio@203.0.113.10 ./scripts/deploy.sh [options]
#   REMOTE_HOST=... ./scripts/deploy.sh --rollback [RELEASE_ID]
#
# Options:
#   (none)            check, upload a new release, build, switch, health-check
#   --skip-checks     skip the local backend tests
#   --dry-run         print the plan; changes nothing locally or remotely
#   --rollback [ID]   switch back to the previous known-good release (or ID);
#                     no upload, no build. Database migrations are NOT reverted.
#   --push-env        upload the local ENV_FILE as the server's shared/.env
#                     (default: the server keeps its own, secrets are generated there)
#   --provision       ALSO install Docker, swap, rsync on the server (idempotent)
#   --firewall        with --provision: also manage UFW (keeps SSH, opens 80/443)
#   --allow-dirty     deploy with uncommitted changes (they ARE shipped)
#   --force-unlock    remove a stale deploy lock before starting
#   -h, --help        show this help
#
# Exit codes:
#   0   deployed (or rolled back) and verified
#   1   failed BEFORE activation; the live release was never touched
#   2   usage error
#   10  failed after activation; automatic rollback succeeded and is healthy
#   11  failed after activation AND the rollback failed -- service is down
#   12  failed after activation and there was no previous release to restore
#   75  another deployment holds the lock
#
# Configuration (environment variables):
#   REMOTE_HOST   ssh target, user@host (REQUIRED; the user must be in the docker group, or root)
#   REMOTE_PATH   app root on the server        (/opt/ciphercast)
#   PROJECT       compose project name          (ciphercast; keeps volume names stable)
#   ENV_FILE      local env, only with --push-env (.env.production)
#   KEEP_RELEASES releases to keep (>=2)        (5)
#   HEALTH_URL    public URL to check           (https://<DOMAIN>/api/health, DOMAIN read from the server env)
#   PUBLIC_HEALTH_POLICY  warn|fail             (warn: a public-only failure does not roll back a healthy stack)
#   SSH_STRICT_HOSTKEY    yes|accept-new        (yes: host must already be in known_hosts)
#   SSH_PORT / SSH_IDENTITY  optional ssh port / key
#
# Server-side logic lives in scripts/deploy-remote.sh. Docs: docs/deploy-vps.md
#
# shellcheck disable=SC2029,SC2329,SC2094  # client-side quoting via printf %q; trap handlers
set -Eeuo pipefail

REMOTE_HOST="${REMOTE_HOST:-}"
REMOTE_PATH="${REMOTE_PATH:-/opt/ciphercast}"
PROJECT="${PROJECT:-ciphercast}"
ENV_FILE="${ENV_FILE:-.env.production}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
PUBLIC_HEALTH_POLICY="${PUBLIC_HEALTH_POLICY:-warn}"
SSH_STRICT_HOSTKEY="${SSH_STRICT_HOSTKEY:-yes}"
SSH_PORT="${SSH_PORT:-}"
SSH_IDENTITY="${SSH_IDENTITY:-}"
LOCAL_HEALTH_TRIES="${LOCAL_HEALTH_TRIES:-30}"
PUBLIC_HEALTH_TRIES="${PUBLIC_HEALTH_TRIES:-10}"
PUBLIC_HEALTH_SLEEP="${PUBLIC_HEALTH_SLEEP:-3}"
LOCK_TTL="${LOCK_TTL:-3600}"
HEALTH_URL="${HEALTH_URL:-}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REMOTE_HELPER="$ROOT/scripts/deploy-remote.sh"

SKIP_CHECKS=0; DRY_RUN=0; PUSH_ENV=0; ALLOW_DIRTY=0
ROLLBACK=0; ROLLBACK_ID=""
PROVISION=0; FIREWALL=0; FORCE_UNLOCK=0

usage() { awk 'NR>1 && !/^#/{exit} NR>1{sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-checks)  SKIP_CHECKS=1 ;;
    --dry-run)      DRY_RUN=1 ;;
    --push-env)     PUSH_ENV=1 ;;
    --provision)    PROVISION=1 ;;
    --firewall)     FIREWALL=1 ;;
    --allow-dirty)  ALLOW_DIRTY=1 ;;
    --force-unlock) FORCE_UNLOCK=1 ;;
    --rollback)
      ROLLBACK=1
      if [[ $# -gt 1 && "${2:0:2}" != "--" ]]; then ROLLBACK_ID="$2"; shift; fi ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
  shift
done

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
info() { printf '\033[36m→\033[0m %s\n' "$*"; }
warn() { printf '\033[33m!\033[0m %s\n' "$*" >&2; }
ok()   { printf '\033[32m✓\033[0m %s\n' "$*"; }
usage_error() { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 2; }
die_pre() { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

STAGE_N=0
stage() { STAGE_N=$((STAGE_N + 1)); bold "[$STAGE_N/9] $*"; }

validate_args() {
  (( ROLLBACK )) && (( PROVISION || FIREWALL || SKIP_CHECKS || PUSH_ENV || ALLOW_DIRTY )) \
    && usage_error "--rollback cannot be combined with --provision/--firewall/--skip-checks/--push-env/--allow-dirty"
  if (( ROLLBACK )) && [[ -n "$ROLLBACK_ID" ]]; then
    [[ "$ROLLBACK_ID" =~ ^[0-9]{8}T[0-9]{6}Z-[a-f0-9]{6,12}$ ]] || usage_error "invalid release id: $ROLLBACK_ID"
  fi
  (( FIREWALL && ! PROVISION )) && usage_error "--firewall requires --provision"
  [[ -n "$REMOTE_HOST" ]] || usage_error "set REMOTE_HOST=user@host (see --help)"
  [[ "$PUBLIC_HEALTH_POLICY" =~ ^(warn|fail)$ ]] || usage_error "PUBLIC_HEALTH_POLICY must be 'warn' or 'fail'"
  [[ "$REMOTE_HOST" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9._:-]+$ ]] || usage_error "REMOTE_HOST must look like user@host"
  [[ "$REMOTE_PATH" =~ ^/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$ && "$REMOTE_PATH" != *..* ]] \
    || usage_error "REMOTE_PATH must be an absolute path of at least two components using only [A-Za-z0-9._-]"
  [[ "$PROJECT" =~ ^[a-z0-9][a-z0-9_-]{0,40}$ ]] || usage_error "invalid PROJECT"
  [[ "$KEEP_RELEASES" =~ ^[0-9]{1,2}$ && "$KEEP_RELEASES" -ge 2 ]] || usage_error "KEEP_RELEASES must be an integer >= 2"
  [[ "$SSH_STRICT_HOSTKEY" =~ ^(yes|accept-new)$ ]] || usage_error "SSH_STRICT_HOSTKEY must be 'yes' or 'accept-new'"
  [[ -z "$SSH_PORT" || "$SSH_PORT" =~ ^[0-9]{1,5}$ ]] || usage_error "invalid SSH_PORT"
  [[ "$LOCAL_HEALTH_TRIES" =~ ^[0-9]{1,3}$ && "$PUBLIC_HEALTH_TRIES" =~ ^[0-9]{1,3}$ ]] || usage_error "health tries must be numeric"
}
validate_args

# ── State machine ────────────────────────────────────────────────────────────
PHASE="init"; ACTIVATED=0; LOCK_HELD=0; FINISHED=0
RELEASE_ID=""; BASELINE="none"; ENV_CHANGED=0
CTL_DIR=""; STAGE_DIR=""; LOCK_TOKEN=""; DOMAIN=""

# ── SSH plumbing: one authenticated connection for the whole run ─────────────
SSH_OPTS=(); RSYNC_SSH=""
setup_ssh() {
  CTL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cc.XXXXXX")"; chmod 700 "$CTL_DIR"
  SSH_OPTS=(-o "ControlMaster=auto" -o "ControlPath=$CTL_DIR/c" -o "ControlPersist=600"
            -o "StrictHostKeyChecking=$SSH_STRICT_HOSTKEY" -o "ServerAliveInterval=15")
  RSYNC_SSH="ssh -o ControlMaster=auto -o ControlPath=$CTL_DIR/c -o ControlPersist=600 -o StrictHostKeyChecking=$SSH_STRICT_HOSTKEY"
  if [[ -n "$SSH_PORT" ]]; then SSH_OPTS+=(-p "$SSH_PORT"); RSYNC_SSH="$RSYNC_SSH -p $SSH_PORT"; fi
  if [[ -n "$SSH_IDENTITY" ]]; then SSH_OPTS+=(-i "$SSH_IDENTITY"); RSYNC_SSH="$RSYNC_SSH -i $SSH_IDENTITY"; fi
  return 0
}

preamble() {
  printf 'export APP_ROOT=%q PROJECT=%q KEEP_RELEASES=%q LOCK_TTL=%q FIREWALL=%q\n' \
    "$REMOTE_PATH" "$PROJECT" "$KEEP_RELEASES" "$LOCK_TTL" "$FIREWALL"
}

rcall() { # rcall <subcommand> [args...]
  local q="" a
  for a in "$@"; do q="$q $(printf '%q' "$a")"; done
  { preamble; cat "$REMOTE_HELPER"; } | ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "bash -s --$q"
}

rval() { # rval <subcommand> <KEY> [args...]
  local sub="$1" key="$2" out; shift 2
  out="$(rcall "$sub" "$@")" || return 1
  printf '%s\n' "$out" | sed -n "s/^$key=//p" | tail -n1
}

take_lock() {
  rcall lock_acquire "$LOCK_TOKEN" "$( (( FORCE_UNLOCK )) && echo force)" \
    || { local rc=$?; (( rc == 75 )) && { FINISHED=1; exit 75; }; die_pre "could not take the deploy lock"; }
  LOCK_HELD=1
}

release_lock() {
  (( LOCK_HELD )) || return 0
  LOCK_HELD=0
  rcall lock_release "$LOCK_TOKEN" >/dev/null 2>&1 \
    || warn "could not release the deploy lock; remove $REMOTE_PATH/deploy.lock on the server (or use --force-unlock)"
}

# ── Automatic rollback ───────────────────────────────────────────────────────
do_rollback_to() { # <release dir>
  local dir="$1"
  info "restoring $dir"
  if (( ENV_CHANGED )); then rcall env_restore "$RELEASE_ID" || warn "could not restore the previous env file"; fi
  rcall activate_dir "$dir" >/dev/null || return 1
  rcall stack_up "$dir" --build || return 1
  rcall verify_process "$dir" >/dev/null || return 1
  rcall health_local "$dir" "$LOCAL_HEALTH_TRIES" >/dev/null || return 1
}

on_exit() {
  local rc=$?
  trap - EXIT
  set +e
  if (( rc != 0 && ! FINISHED )); then
    if (( ACTIVATED )); then
      printf '\n\033[31m✗ DEPLOYMENT FAILED after activating release %s\033[0m\n' "$RELEASE_ID" >&2
      rcall logs 40 2>/dev/null | sed 's/^/    /' >&2
      if [[ "$BASELINE" == "none" ]]; then
        printf '\033[31m✗ NO ROLLBACK POSSIBLE: there was no healthy previous release (first deployment).\033[0m\n' >&2
        printf '  The failed release was kept at %s/releases/%s for diagnosis.\n' "$REMOTE_PATH" "$RELEASE_ID" >&2
        rc=12
      elif do_rollback_to "$BASELINE" >&2; then
        printf '\033[33m! Rolled back to %s and verified it is healthy.\033[0m\n' "$BASELINE" >&2
        printf '  Failed release kept at %s/releases/%s. Database migrations from it were NOT reverted;\n' "$REMOTE_PATH" "$RELEASE_ID" >&2
        printf '  the pre-deploy dump is %s/shared/backups/pre_%s.sql.gz (see docs/deploy-vps.md).\n' "$REMOTE_PATH" "$RELEASE_ID" >&2
        rcall record_rollback "$REMOTE_PATH/releases/$RELEASE_ID" >/dev/null 2>&1
        rc=10
      else
        printf '\033[31m✗ ROLLBACK ALSO FAILED. The service may be down.\033[0m\n' >&2
        printf '  Recover by hand: see "Deploying with scripts/deploy.sh" in docs/deploy-vps.md.\n' >&2
        rc=11
      fi
    elif [[ "$PHASE" == "preactivation" ]]; then
      printf '\n\033[31m✗ DEPLOYMENT FAILED before activation; the live release was not changed.\033[0m\n' >&2
      [[ -n "$RELEASE_ID" ]] && printf '  Any partial upload (%s) is cleaned up on the next deploy.\n' "$RELEASE_ID" >&2
    fi
  fi
  release_lock
  if [[ -n "$CTL_DIR" && -d "$CTL_DIR" ]]; then
    [[ -S "$CTL_DIR/c" ]] && ssh -o "ControlPath=$CTL_DIR/c" -O exit "$REMOTE_HOST" >/dev/null 2>&1
    rm -rf "$CTL_DIR"
  fi
  [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]] && rm -rf "$STAGE_DIR"
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ── Local checks and artifact ────────────────────────────────────────────────
sha256_manifest() {
  local dir="$1" tool=(sha256sum)
  command -v sha256sum >/dev/null 2>&1 || tool=(shasum -a 256)
  (cd "$dir" && find . -type f ! -name MANIFEST.sha256 -print0 | sort -z | xargs -0 "${tool[@]}" > MANIFEST.sha256)
}

local_checks() {
  if (( SKIP_CHECKS )); then warn "skipping local tests"; return 0; fi
  local py="$ROOT/backend/.venv/bin/python"
  if [[ ! -x "$py" ]]; then warn "backend/.venv missing; skipping tests (run 'make setup' or pass --skip-checks to silence)"; return 0; fi
  info "backend tests"
  (cd "$ROOT/backend" && "$py" -m pytest -q) || die_pre "backend tests failed"
}

check_tree() {
  command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 || return 0
  if [[ -n "$(git -C "$ROOT" status --porcelain)" ]]; then
    (( ALLOW_DIRTY )) || die_pre "uncommitted changes would be shipped untracked by git history; commit them or pass --allow-dirty"
    warn "deploying with uncommitted changes (--allow-dirty)"
  fi
}

# Everything git knows about (tracked + untracked, minus ignored) so .env, models, storage, node_modules never ship.
build_artifact() {
  STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ciphercast-release.XXXXXX")"
  info "staging source tree"
  (cd "$ROOT" && git ls-files -z --cached --others --exclude-standard \
     | grep -zv -e '^backups/' -e '^storage/' -e '^course/' -e '^lessons/' -e '^\.env' \
     | rsync -a --from0 --files-from=- ./ "$STAGE_DIR/") || die_pre "could not stage the source tree"
  local f
  for f in backend/Dockerfile infrastructure/Dockerfile.backend-prod infrastructure/docker-compose.yml \
           infrastructure/docker-compose.prod.yml infrastructure/caddy/Caddyfile frontend/Dockerfile; do
    [[ -s "$STAGE_DIR/$f" ]] || die_pre "staged tree is missing $f (is it git-added?)"
  done
  sha256_manifest "$STAGE_DIR"
}

new_release_id() {
  local sha=""
  if command -v git >/dev/null 2>&1 && git -C "$ROOT" rev-parse --short=7 HEAD >/dev/null 2>&1; then
    sha="$(git -C "$ROOT" rev-parse --short=7 HEAD)"
  fi
  [[ -n "$sha" ]] || sha="$(LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c 7)"
  printf '%s-%s' "$(date -u +%Y%m%dT%H%M%SZ)" "$sha"
}

dry_run_plan() {
  bold "DRY RUN: nothing is built, uploaded or changed"
  echo "  target : $REMOTE_HOST:$REMOTE_PATH  (compose project '$PROJECT')"
  if (( ROLLBACK )); then
    echo "  1. take the deploy lock; pick ${ROLLBACK_ID:-the previous known-good release}; verify it is complete"
    echo "  2. switch the symlink, recreate the stack from it (cached build), verify containers + health"
    echo "  Database migrations are NOT reverted."
    return 0
  fi
  echo "  1. local checks: $( (( SKIP_CHECKS )) && echo skipped || echo 'backend tests'); git tree $( (( ALLOW_DIRTY )) && echo 'may be dirty' || echo 'must be clean')"
  echo "  2. stage git-tracked files (no .env, models, storage), checksum manifest"
  (( PROVISION )) && echo "  3. PROVISION server (docker, swap, rsync$( (( FIREWALL )) && echo ', ufw'))"
  echo "  4. server preflight (docker, compose >= 2.24, disk), deploy lock"
  echo "  5. upload to releases/<id>.partial, verify checksums, link shared .env + voice models"
  (( PUSH_ENV )) && echo "     --push-env: upload $ENV_FILE as shared/.env"
  echo "  6. validate shared/.env on the server (no placeholders, real LLM, Kokoro models present)"
  echo "  7. build images in the new release (old release keeps serving), pg_dump to shared/backups"
  echo "  8. switch 'current', recreate the stack (alembic migrates on backend start), verify containers"
  echo "  9. health: containers healthy + https://<DOMAIN>/api/health via Caddy on the server, then publicly"
  echo " 10. mark last-good, prune to $KEEP_RELEASES releases"
  echo "  On failure after step 8: automatic rollback to the previous release (if one was healthy)."
}

public_health() {
  local url="$HEALTH_URL" i code rc=0
  [[ -n "$url" ]] || url="https://$DOMAIN/api/health"
  for ((i = 1; i <= PUBLIC_HEALTH_TRIES; i++)); do
    rc=0; code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null)" || rc=$?
    code="${code:-000}"
    if (( rc == 0 )) && [[ "$code" == "200" ]]; then ok "$url → 200"; return 0; fi
    sleep "$PUBLIC_HEALTH_SLEEP"
  done
  case "$rc" in
    6)  warn "$url: DNS does not resolve (is the A record set?)" ;;
    7|28) warn "$url: unreachable (firewall 80/443?)" ;;
    35|51|58|60|77) warn "$url: TLS problem (certificate not issued yet? check 'docker compose logs caddy')" ;;
    0)  warn "$url → HTTP $code" ;;
    *)  warn "$url: curl error $rc" ;;
  esac
  return 1
}

# ════════════════════════════════ main ═══════════════════════════════════════
cd "$ROOT"
[[ -f "$REMOTE_HELPER" ]] || die_pre "missing $REMOTE_HELPER"

if (( DRY_RUN )); then dry_run_plan; FINISHED=1; exit 0; fi

if (( ROLLBACK )); then
  setup_ssh
  info "connecting to $REMOTE_HOST"
  ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" true || die_pre "cannot connect to $REMOTE_HOST"
  RELEASE_ID="rollback-$$"; LOCK_TOKEN="rollback-$$-$(date +%s)"
  take_lock
  if [[ -n "$ROLLBACK_ID" ]]; then target="$REMOTE_PATH/releases/$ROLLBACK_ID"
  else target="$(rval rollback_target PREVIOUS)" || die_pre "could not determine the previous release"; fi
  [[ -n "$target" && "$target" != "none" ]] || die_pre "no known-good previous release exists to roll back to"
  from="$(rval current CURRENT || true)"
  info "rolling back to $target"
  rcall activate_dir "$target" >/dev/null || die_pre "$target is not a complete, runnable release"
  rcall stack_up "$target" --build || die_pre "could not start the target release"
  rcall verify_process "$target" >/dev/null || die_pre "the restored release is not running correctly"
  rcall health_local "$target" "$LOCAL_HEALTH_TRIES" >/dev/null || die_pre "the restored release failed its health check"
  [[ -n "$from" && "$from" != "none" && "$from" != "$target" ]] && rcall record_rollback "$from" >/dev/null || true
  ok "rolled back to $(basename "$target"); database migrations (if any) were NOT reverted"
  FINISHED=1; exit 0
fi

stage "preflight and local checks"
PHASE="preactivation"
command -v rsync >/dev/null 2>&1 || die_pre "rsync is required locally"
command -v git >/dev/null 2>&1 || die_pre "git is required (the artifact is the git file list)"
check_tree
local_checks
if (( PUSH_ENV )); then
  [[ -f "$ENV_FILE" ]] || die_pre "--push-env: $ENV_FILE not found"
  [[ "$(stat -f %Lp "$ENV_FILE" 2>/dev/null || stat -c %a "$ENV_FILE")" =~ ^[46]00$ ]] || warn "$ENV_FILE is readable by others; chmod 600 it"
fi
RELEASE_ID="$(new_release_id)"

stage "artifact"
build_artifact
info "$(find "$STAGE_DIR" -type f | wc -l | tr -d ' ') files staged (release $RELEASE_ID)"

stage "server preflight"
setup_ssh
ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" true || die_pre "cannot connect to $REMOTE_HOST"
if (( PROVISION )); then
  info "provisioning the server (idempotent; installs packages)"
  rcall provision || die_pre "provisioning failed"
fi
rcall preflight >/dev/null || die_pre "server preflight failed (see above)"
LOCK_TOKEN="$RELEASE_ID"
take_lock
rcall layout || die_pre "could not create the release layout on the server"
BASELINE="$(rval baseline BASELINE)" || die_pre "could not inspect the current deployment"
if [[ "$BASELINE" == "none" ]]; then warn "no healthy existing release: this deployment has no rollback target"
else info "known-good baseline: $BASELINE"; fi

stage "upload"
if (( PUSH_ENV )); then
  rsync -a -e "$RSYNC_SSH" "$ENV_FILE" "$REMOTE_HOST:$REMOTE_PATH/shared/.env.incoming" || die_pre "env upload failed"
  ENV_CHANGED="$(rval env_install ENV_CHANGED "$RELEASE_ID")" || die_pre "could not install the env file"
fi
rcall release_prepare "$RELEASE_ID" || die_pre "could not create the release directory"
rsync -az -e "$RSYNC_SSH" "$STAGE_DIR/" "$REMOTE_HOST:$REMOTE_PATH/releases/$RELEASE_ID.partial/" || die_pre "artifact upload failed"
DOMAIN="$(rval env_check DOMAIN)" || die_pre "server env is not ready"
rcall voice_check || die_pre "voice models are not ready"
rcall release_finalize "$RELEASE_ID" >/dev/null || die_pre "uploaded artifact failed verification"
ok "server env valid; release uploaded and verified"

stage "build images (the live release keeps serving)"
rcall build "$RELEASE_ID" || die_pre "image build failed (nothing was activated)"

stage "database backup"
rcall db_backup "$RELEASE_ID" || die_pre "pre-deploy database backup failed (nothing was activated)"

stage "activate and recreate the stack (a short interruption; migrations run on backend start)"
ACTIVATED=1
rcall activate "$RELEASE_ID" >/dev/null || exit 1
rcall stack_up "$REMOTE_PATH/releases/$RELEASE_ID" || exit 1

stage "health checks"
rcall verify_process "$REMOTE_PATH/releases/$RELEASE_ID" >/dev/null || exit 1
hl="$(rcall health_local "$REMOTE_PATH/releases/$RELEASE_ID" "$LOCAL_HEALTH_TRIES")" || exit 1
ok "local health: $(printf '%s' "$hl" | tr '\n' ' ')"
if ! public_health; then
  if [[ "$PUBLIC_HEALTH_POLICY" == "fail" ]]; then warn "PUBLIC_HEALTH_POLICY=fail: treating this as a failed deployment"; exit 1; fi
  warn "the stack is healthy on the server, so it is NOT being rolled back; fix DNS/TLS/firewall"
fi

stage "commit and cleanup"
rcall commit "$RELEASE_ID" || warn "release is live but retention cleanup failed"
FINISHED=1
ok "deployed release $RELEASE_ID → https://$DOMAIN"
exit 0
