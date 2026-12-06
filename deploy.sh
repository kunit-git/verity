#!/usr/bin/env bash
#
# Deploy or update the production Docker stack (docker-compose.prod.yml).
#
#   ./deploy.sh                 build and (re)start from the current checkout
#   ./deploy.sh --pull          git pull --ff-only first
#   ./deploy.sh --skip-backup   do not dump the database before updating
#
# Steps: check configuration -> optional git pull -> back up the running
# database -> build images -> start and wait for health checks -> smoke test.
# It never removes volumes or resets data. Migrations run on backend startup,
# so an update is not complete until the backend is healthy again.
#
# Environment overrides:
#   VERITY_ENV_FILE        settings file (default: .env.production)
#   VERITY_BACKUP_DIR      where database dumps go (default: backups)
#   VERITY_WAIT_TIMEOUT    seconds to wait for healthy containers (default: 300)
#   COMPOSE_PROJECT_NAME   Compose project (default from the file: verity-prod)
#
set -euo pipefail

cd "$(dirname "$0")"

ENV_FILE="${VERITY_ENV_FILE:-.env.production}"
BACKUP_DIR="${VERITY_BACKUP_DIR:-backups}"
WAIT_TIMEOUT="${VERITY_WAIT_TIMEOUT:-300}"
COMPOSE_FILE_PATH="docker-compose.prod.yml"
LOCK_DIR=".deploy.lock"

DO_PULL=0
DO_BACKUP=1

usage() { sed -n '3,18p' "$0" | sed 's/^# \{0,1\}//'; }

for arg in "$@"; do
    case "$arg" in
        --pull) DO_PULL=1 ;;
        --skip-backup) DO_BACKUP=0 ;;
        --pulled) ;; # internal: set when re-run after pulling
        -h | --help) usage; exit 0 ;;
        *) echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

compose() { docker compose -f "$COMPOSE_FILE_PATH" --env-file "$ENV_FILE" "$@"; }

# Read KEY from the env file without sourcing it (values may contain shell
# metacharacters). The last assignment wins, as in Compose.
env_value() {
    local line
    line="$(grep -E "^[[:space:]]*$1=" "$ENV_FILE" | tail -n 1 || true)"
    line="${line#*=}"
    line="${line%\"}"; line="${line#\"}"
    line="${line%\'}"; line="${line#\'}"
    printf '%s' "$line"
}

# --- Pull first, then re-run the updated script --------------------------------
if [[ "$DO_PULL" == 1 ]]; then
    step "Updating checkout"
    git pull --ff-only
    args=(--pulled)
    [[ "$DO_BACKUP" == 0 ]] && args+=(--skip-backup)
    exec "$0" "${args[@]}"
fi

# --- One deploy at a time ------------------------------------------------------
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    die "Another deploy appears to be running ($LOCK_DIR exists). Remove it if that deploy is no longer running."
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

# --- Preflight -----------------------------------------------------------------
step "Checking configuration"

command -v docker >/dev/null || die "docker is not installed."
docker compose version >/dev/null 2>&1 || die "The Docker Compose plugin is not installed."
docker info >/dev/null 2>&1 || die "Cannot reach the Docker daemon (is it running, and may this user use it?)."

[[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found. Create it from .env.production.example (see INSTALL.md)."
if [[ -n "$(find "$ENV_FILE" -perm -004 2>/dev/null)" ]]; then
    warn "$ENV_FILE is world-readable; run: chmod 600 $ENV_FILE"
fi

SERVER_NAME="$(env_value VERITY_SERVER_NAME)"
SECRET_KEY_VALUE="$(env_value SECRET_KEY)"
[[ -n "$SERVER_NAME" ]] || die "VERITY_SERVER_NAME is empty in $ENV_FILE."
[[ "$SERVER_NAME" != "verity.example.com" ]] || die "VERITY_SERVER_NAME is still the example hostname."
[[ -n "$(env_value DB_PASSWORD)" ]] || die "DB_PASSWORD is empty in $ENV_FILE."
(( ${#SECRET_KEY_VALUE} >= 50 )) || die "SECRET_KEY in $ENV_FILE must be at least 50 characters."
unset SECRET_KEY_VALUE

# Validates the Compose file and variable interpolation without printing secrets.
compose config --quiet

# Use Compose's interpolation inputs, including shell overrides and dotenv comments.
TLS_CONFIG="$(compose config --environment | sed -n '/^\(VERITY_TLS\|HTTP_PORT\|HTTPS_PORT\)=/p')"
tls_value() { sed -n "s/^$1=//p" <<< "$TLS_CONFIG"; }
TLS_MODE="$(tls_value VERITY_TLS)"; TLS_MODE="${TLS_MODE:-nginx}"
case "$TLS_MODE" in
nginx)
    TLS_DIR="$(env_value TLS_DIR)"; TLS_DIR="${TLS_DIR:-/etc/letsencrypt}"
    CERT_DIR="$TLS_DIR/live/$SERVER_NAME"
    CERT_HELP="Issue one first (INSTALL.md, Production with Docker Compose, step 3)."
    if [[ -r "$TLS_DIR/live" ]]; then
        [[ -e "$CERT_DIR/fullchain.pem" && -e "$CERT_DIR/privkey.pem" ]] \
            || die "No certificate at $CERT_DIR. $CERT_HELP"
    elif [[ -x "$TLS_DIR" && ! -e "$TLS_DIR/live" ]]; then
        # Certbot creates live/ with its first certificate. An empty TLS_DIR is
        # often one Docker created for the bind mount.
        die "$TLS_DIR/live does not exist, so no certificate has been issued. $CERT_HELP"
    else
        warn "Cannot read $TLS_DIR/live as $(id -un); not checking for the certificate. Nginx fails to start without it."
    fi
    ;;
proxy)
    # Plain HTTP that trusts forwarded headers must not be reachable directly.
    HTTP_PORT_VALUE="$(tls_value HTTP_PORT)"
    case "$HTTP_PORT_VALUE" in
        127.*:* | "[::1]:"*) ;;
        *) die "VERITY_TLS=proxy needs HTTP_PORT on a loopback address, such as 127.0.0.1:8002 (now: '${HTTP_PORT_VALUE:-80}')." ;;
    esac
    # Nothing listens on container port 443 in this mode, but Compose still
    # publishes HTTPS_PORT; keep it off public interfaces and free ports.
    case "$(tls_value HTTPS_PORT)" in
        127.*:* | "[::1]:"*) ;;
        *) warn "VERITY_TLS=proxy: set HTTPS_PORT to an unused loopback port, such as 127.0.0.1:8443, so host port 443 is not taken." ;;
    esac
    ;;
*) die "VERITY_TLS must be 'nginx' or 'proxy', not '$TLS_MODE'." ;;
esac

if [[ -d .git ]] && [[ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
    warn "The checkout has uncommitted changes; they will be deployed."
fi
REVISION="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
echo "Deploying revision $REVISION for $SERVER_NAME"

# --- Back up the running database ----------------------------------------------
if [[ "$DO_BACKUP" == 1 ]] && [[ -n "$(compose ps --status running --quiet db 2>/dev/null)" ]]; then
    step "Backing up the database"
    mkdir -p "$BACKUP_DIR"
    BACKUP_FILE="$BACKUP_DIR/verity-prod-$(date -u +%Y%m%dT%H%M%SZ)-$REVISION.dump"
    (
        umask 077
        compose exec -T db pg_dump -U verity --format=custom --no-owner --no-acl verity > "$BACKUP_FILE"
    ) || { rm -f "$BACKUP_FILE"; die "pg_dump failed; nothing was changed."; }
    [[ -s "$BACKUP_FILE" ]] || { rm -f "$BACKUP_FILE"; die "Backup is empty; nothing was changed."; }
    compose exec -T db pg_restore --list < "$BACKUP_FILE" >/dev/null \
        || die "Backup $BACKUP_FILE could not be read back; nothing was changed."
    echo "Saved $BACKUP_FILE ($(du -h "$BACKUP_FILE" | cut -f1)). Copy it off this host."
elif [[ "$DO_BACKUP" == 1 ]]; then
    echo "Database is not running; no backup taken (first deploy?)."
else
    warn "Skipping the pre-deploy backup."
fi

# --- Build and start -----------------------------------------------------------
step "Building images"
compose build --pull

step "Starting containers (waiting up to ${WAIT_TIMEOUT}s for health checks)"
if ! compose up -d --remove-orphans --wait --wait-timeout "$WAIT_TIMEOUT"; then
    compose ps || true
    compose logs --tail=80 backend web || true
    die "Containers did not become healthy. ${BACKUP_FILE:+Pre-deploy backup: $BACKUP_FILE}"
fi

# --- Smoke test through Nginx --------------------------------------------------
step "Smoke testing"
if [[ "$TLS_MODE" == proxy ]]; then
    smoke=(--header "X-Forwarded-Proto: https" "http://127.0.0.1/api/v1/auth/setup/")
else
    smoke=(--no-check-certificate "https://127.0.0.1/api/v1/auth/setup/")
fi
if ! response="$(compose exec -T web wget -q -O - \
        --header "Host: $SERVER_NAME" "${smoke[@]}" 2>&1)"; then
    compose logs --tail=80 backend web || true
    die "API request through Nginx failed: $response"
fi
case "$response" in
    *'"setup_required":true'*)
        warn "No admin exists yet. Open https://$SERVER_NAME now and complete first-admin setup." ;;
    *'"setup_required":false'*) ;;
    *) die "Unexpected API response through Nginx: $response" ;;
esac

compose ps
step "Deployed $REVISION to https://$SERVER_NAME"
