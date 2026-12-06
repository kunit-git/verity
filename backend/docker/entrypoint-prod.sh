#!/usr/bin/env bash
#
# Production container entrypoint for the Verity backend.
#
# Waits for PostgreSQL, applies migrations, seeds built-in relation types,
# publishes Django admin static files to the shared volume served by Nginx,
# then hands off to the command (Gunicorn by default).
#
# Unlike the development entrypoint it never resets the database, recreates
# accounts, or loads example data. Create the first admin through the web app's
# first-admin setup, or with the commands in INSTALL.md.
#
set -euo pipefail

for flag in RECREATE_DB RECREATE_ADMIN LOAD_EXAMPLE; do
    case "${!flag:-}" in
        "" | 0 | false | FALSE | no | NO | off | OFF) ;;
        *)
            echo "${flag} is a development-only flag and is not supported by the production image." >&2
            exit 1
            ;;
    esac
done

python /app/docker/wait_for_db.py

echo "Applying database migrations..."
python manage.py migrate --noinput
python manage.py seed_data

echo "Collecting static files..."
python manage.py collectstatic --noinput --clear --verbosity 0

echo "Starting: $*"
exec "$@"
