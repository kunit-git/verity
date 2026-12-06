# Verity backend (Django) images.
#
#   dev   Django development server with test tools; used by docker-compose.yml.
#   prod  Gunicorn, production settings, non-root; the default build target,
#         used by docker-compose.prod.yml.

FROM python:3.14-slim AS base

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_ROOT_USER_ACTION=ignore

WORKDIR /app

# Install runtime dependencies first so the layer is cached across code changes.
COPY requirements.txt /app/requirements.txt
RUN pip install -r requirements.txt


FROM base AS dev

ENV DJANGO_SETTINGS_MODULE=verity.settings.development

COPY requirements-dev.txt /app/requirements-dev.txt
RUN pip install -r requirements-dev.txt

# Application source (shadowed by a bind mount in development).
COPY . /app

EXPOSE 8000

# The entrypoint waits for the DB, migrates, seeds, and optionally provisions
# the admin before handing off to the command below. Invoked via bash so it
# works even when a dev bind-mount shadows the image's executable bit.
ENTRYPOINT ["bash", "/app/entrypoint.sh"]
CMD ["python", "manage.py", "runserver", "0.0.0.0:8000"]


FROM base AS prod

ENV DJANGO_SETTINGS_MODULE=verity.settings.production \
    WEB_CONCURRENCY=3

RUN groupadd --system --gid 10001 verity \
    && useradd --system --uid 10001 --gid verity --home-dir /nonexistent --shell /usr/sbin/nologin verity

# Source stays root-owned and read-only to the app user. Only STATIC_ROOT is
# writable; Compose mounts a volume there that Nginx serves.
COPY . /app
RUN python -m compileall -q /app \
    && mkdir -p /app/staticfiles \
    && chown verity:verity /app/staticfiles

USER verity

EXPOSE 8000

HEALTHCHECK --interval=15s --timeout=5s --start-period=60s --retries=3 \
    CMD ["python", "-c", "import socket; socket.create_connection(('127.0.0.1', 8000), 3).close()"]

ENTRYPOINT ["bash", "/app/docker/entrypoint-prod.sh"]
# Worker count comes from WEB_CONCURRENCY. The long timeout matches the AI
# agent's streaming responses and the Nginx proxy_read_timeout. The control
# socket would need a writable home directory and is not used in containers.
CMD ["gunicorn", "verity.wsgi:application", \
     "--bind", "0.0.0.0:8000", \
     "--timeout", "180", \
     "--no-control-socket", \
     "--access-logfile", "-", \
     "--error-logfile", "-"]
