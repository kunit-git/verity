#!/usr/bin/env bash
#
# Development container entrypoint for the Verity backend. The production
# image uses docker/entrypoint-prod.sh, which has none of the reset flags below.
#
# On every start it waits for Postgres, brings the schema up to date
# (running migrations only when there is something to apply), seeds the
# built-in relation types, and ensures the admin account exists.
#
# Two env flags let you trigger destructive resets without editing this file:
#   RECREATE_DB=1      drop and recreate the database, then migrate + seed
#   RECREATE_ADMIN=1   delete and recreate the admin user
#
set -euo pipefail

is_true() {
    case "${1:-}" in
        1 | true | TRUE | yes | YES | on | ON) return 0 ;;
        *) return 1 ;;
    esac
}

# Connect to the maintenance database: RECREATE_DB may drop the app database.
python /app/docker/wait_for_db.py postgres

if is_true "${RECREATE_DB:-0}"; then
    echo "RECREATE_DB set — dropping and recreating the database..."
    python manage.py seed_data --reset
else
    echo "Applying database migrations..."
    python manage.py migrate --noinput
    python manage.py seed_data
fi

if is_true "${RECREATE_ADMIN:-0}"; then
    echo "RECREATE_ADMIN set — recreating the admin user..."
    python manage.py ensure_admin --recreate
elif [[ -n "${DJANGO_SUPERUSER_PASSWORD:-}" ]]; then
    python manage.py ensure_admin
else
    echo "No admin password configured. Complete first-admin setup in the local web app."
fi

if is_true "${LOAD_EXAMPLE:-0}"; then
    echo "LOAD_EXAMPLE set — loading example vaults..."
    python manage.py populate_example
fi

echo "Starting: $*"
exec "$@"
