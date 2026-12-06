"""Block until PostgreSQL accepts connections, for container entrypoints.

Usage: python docker/wait_for_db.py [database] [timeout-seconds]

Connection settings come from the same DB_* variables Django uses. The database
argument defaults to DB_NAME; the development entrypoint passes "postgres" so it
can still connect when RECREATE_DB is about to drop the application database.
"""

import os
import sys
import time

import psycopg


def main() -> int:
    dbname = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("DB_NAME", "verity")
    timeout = float(sys.argv[2]) if len(sys.argv) > 2 else 60
    host = os.environ.get("DB_HOST", "db")
    port = os.environ.get("DB_PORT", "5432")
    print(f"Waiting for database at {host}:{port}...", flush=True)

    deadline = time.monotonic() + timeout
    while True:
        try:
            psycopg.connect(
                host=host,
                port=port,
                user=os.environ.get("DB_USER", "verity"),
                password=os.environ.get("DB_PASSWORD", ""),
                dbname=dbname,
                connect_timeout=5,
            ).close()
        except Exception as exc:  # noqa: BLE001
            if time.monotonic() > deadline:
                print(f"Database not reachable after {timeout:.0f}s: {exc}", file=sys.stderr)
                return 1
            time.sleep(1)
        else:
            print("Database is ready.", flush=True)
            return 0


if __name__ == "__main__":
    sys.exit(main())
