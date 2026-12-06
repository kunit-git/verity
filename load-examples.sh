#!/usr/bin/env bash
#
# Load the six example vaults and the read-only `demo` account.
#
#   ./load-examples.sh                      development stack (docker-compose.yml)
#   ./load-examples.sh --prod               production stack (docker-compose.prod.yml)
#   ./load-examples.sh --yes                do not ask for confirmation
#   ./load-examples.sh --skip-backup        production: do not dump the database first
#   ./load-examples.sh --keep-demo-password production: keep the published demo password
#
# Runs `manage.py populate_example` in the running backend container. That
# replaces the example vaults and the `demo` account (including edits made
# there); other vaults and users are untouched. A site-admin account must
# already exist; the first one becomes admin of every example vault, and
# `demo` becomes a viewer.
#
# On production the script backs up the database and prompts for a new demo
# password before replacing the examples, because the default is published.
#
# Environment overrides (production):
#   VERITY_ENV_FILE        settings file (default: .env.production)
#   VERITY_BACKUP_DIR      where database dumps go (default: backups)
#
set -euo pipefail

cd "$(dirname "$0")"

PROD=0
ASSUME_YES=0
DO_BACKUP=1
CHANGE_DEMO_PASSWORD=1

usage() { sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'; }

for arg in "$@"; do
    case "$arg" in
        --prod) PROD=1 ;;
        --yes | -y) ASSUME_YES=1 ;;
        --skip-backup) DO_BACKUP=0 ;;
        --keep-demo-password) CHANGE_DEMO_PASSWORD=0 ;;
        -h | --help) usage; exit 0 ;;
        *) echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

if [[ "$PROD" == 1 ]]; then
    if [[ "$CHANGE_DEMO_PASSWORD" == 1 && ! -t 0 ]]; then
        die "Run from a terminal to set a new demo password, or explicitly pass --keep-demo-password."
    fi
    ENV_FILE="${VERITY_ENV_FILE:-.env.production}"
    BACKUP_DIR="${VERITY_BACKUP_DIR:-backups}"
    [[ -f "$ENV_FILE" ]] || die "$ENV_FILE not found."
    compose() { docker compose -f docker-compose.prod.yml --env-file "$ENV_FILE" "$@"; }
    STACK="production"
else
    compose() { docker compose -f docker-compose.yml "$@"; }
    STACK="development"
fi

# --- Preflight -----------------------------------------------------------------
step "Checking the $STACK stack"

command -v docker >/dev/null || die "docker is not installed."
docker info >/dev/null 2>&1 || die "Cannot reach the Docker daemon."
if [[ -z "$(compose ps --status running --quiet backend 2>/dev/null)" ]]; then
    if [[ "$PROD" == 1 ]]; then
        die "The production backend is not running. Start it with ./deploy.sh."
    elif [[ -n "$(docker ps --quiet --filter label=com.docker.compose.project=verity-prod --filter label=com.docker.compose.service=backend)" ]]; then
        die "The development backend is not running, but the production one is. Use: $0 --prod"
    fi
    die "The development backend is not running. Start it with: docker compose up -d"
fi

# The production image holds its own copy of the code. An image built before
# the demo account became read-only would still make it an editor.
compose exec -T backend grep -q 'user=self._author, role="viewer"' \
        apps/items/management/commands/populate_example.py \
    || die "The running backend predates the read-only demo account. Rebuild it first$([[ "$PROD" == 1 ]] && echo ' (./deploy.sh)')."

compose exec -T backend python manage.py shell -c \
        "from django.contrib.auth import get_user_model as g; import sys; sys.exit(0 if g().objects.filter(is_site_admin=True).exists() else 1)" \
    || die "No site-admin account exists. Complete first-admin setup in the browser first."

# --- Confirm -------------------------------------------------------------------
if [[ "$ASSUME_YES" != 1 ]]; then
    cat <<EOF

This loads into the $STACK database:
  AV System, Avionics FMS, Medical Device, Financial Risk Management,
  DoD RFP Response, Enterprise Software Deal
Existing example vaults and the 'demo' account are deleted and recreated,
including any edits made in them. Other vaults and users are not changed.
EOF
    read -r -p "Continue? [y/N] " answer
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "Cancelled; nothing was changed."; exit 1; }
fi

# --- Back up (production) ------------------------------------------------------
if [[ "$PROD" == 1 && "$DO_BACKUP" == 1 ]]; then
    step "Backing up the database"
    mkdir -p "$BACKUP_DIR"
    BACKUP_FILE="$BACKUP_DIR/verity-prod-$(date -u +%Y%m%dT%H%M%SZ)-before-examples.dump"
    (
        umask 077
        compose exec -T db pg_dump -U verity --format=custom --no-owner --no-acl verity > "$BACKUP_FILE"
    ) || { rm -f "$BACKUP_FILE"; die "pg_dump failed; nothing was changed."; }
    [[ -s "$BACKUP_FILE" ]] || { rm -f "$BACKUP_FILE"; die "Backup is empty; nothing was changed."; }
    compose exec -T db pg_restore --list < "$BACKUP_FILE" >/dev/null \
        || die "Backup $BACKUP_FILE could not be read back; nothing was changed."
    echo "Saved $BACKUP_FILE ($(du -h "$BACKUP_FILE" | cut -f1))."
elif [[ "$PROD" == 1 ]]; then
    warn "Skipping the backup."
fi

# --- Load ----------------------------------------------------------------------
step "Loading example vaults (this takes a minute)"
if [[ "$PROD" == 1 && "$CHANGE_DEMO_PASSWORD" == 1 ]]; then
    compose exec backend python manage.py populate_example --prompt-demo-password
else
    if [[ "$PROD" == 1 ]]; then
        warn "'demo' keeps the published password DEMOdemo123!; anyone can sign in and read the example vaults."
    fi
    compose exec -T backend python manage.py populate_example
fi

step "Example vaults loaded"
if [[ "$PROD" != 1 ]]; then
    echo "Demo login: demo / DEMOdemo123! (viewer in each example vault)"
fi
