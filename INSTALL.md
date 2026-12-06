# Installation and public HTTPS deployment

[Documentation index](docs/README.md) · [Configuration](docs/configuration.md) ·
[Operations](docs/operations.md) · [Troubleshooting](docs/troubleshooting.md)

Use `docker-compose.yml` for local evaluation/development. For a publicly
reachable app, choose either [production with Docker Compose](#production-with-docker-compose)
or the [host-based HTTPS deployment](#public-https-deployment). Public network
access still requires a Verity login and vault permissions; it does not make
project data anonymously readable.

## Local installation with Docker Compose

Install Docker with the Compose plugin and check out the repository. From its root:

```bash
docker compose up -d --build
docker compose logs -f backend
```

The services are PostgreSQL 16, Django's development server, and Vite. They bind
to localhost at ports 5432, 8000, and 5173 respectively. The backend migrates and
seeds built-in relation types for existing vaults. There is no automatic default
administrator password or vault on a fresh database.

Open **http://localhost:5173**, complete first-admin setup, and follow the
[first-vault instructions](README.md#quick-start-with-docker). After selecting a
vault, follow the [user guide](docs/user-guide.md).

```bash
docker compose ps
docker compose logs --tail=100 backend frontend
docker compose down                 # preserves the database volume
```

For unattended evaluation, explicitly export `DJANGO_SUPERUSER_PASSWORD` and
optionally `DJANGO_SUPERUSER_USERNAME`/`DJANGO_SUPERUSER_EMAIL` before `up`.
An existing admin keeps its password. Existing non-admin users are never promoted
by provisioning. Do not use the destructive recreate flags for password recovery;
use [Operations](docs/operations.md#account-recovery).

To load synthetic examples after creating an admin:

```bash
docker compose exec backend python manage.py populate_example
```

This replaces the six example vaults and the `demo` account, including edits
there. Use only in an evaluation database. The demo login is `demo` /
`DEMOdemo123!`, a read-only viewer in each example vault. See [startup controls](docs/configuration.md#docker-startup-controls)
for the exact behavior of reset and example flags.

`./load-examples.sh` does the same with checks and a confirmation prompt. With
`--prod` it targets the production stack, backs up the database, and prompts
for a new demo password before replacing the examples. Run from a terminal
for the password prompt.

## Production with Docker Compose

`docker-compose.prod.yml` runs three containers on one Linux host:

| Service | Image | Role |
| --- | --- | --- |
| `db` | `postgres:16-alpine` | Database on the `verity-prod_pgdata` volume; reachable only from `backend`. |
| `backend` | `backend/Dockerfile` (`prod` stage) | Gunicorn with production settings as a non-root user. Not published on any host port. |
| `web` | `frontend/Dockerfile` (`prod` stage) | Nginx: serves the built SPA and Django admin static files, proxies `/api/` and `/admin/`, terminates TLS, and applies the same rate limits as [nginx.conf](docs/deployment/nginx.conf). Publishes ports 80 and 443, or one loopback HTTP port [behind another TLS proxy](#behind-another-tls-proxy). |

On every start the backend waits for the database, applies migrations, seeds
built-in relation types, and publishes admin static files. It refuses to start if
`RECREATE_DB`, `RECREATE_ADMIN`, or `LOAD_EXAMPLE` is set: those development
flags do not exist in production. The project name `verity-prod` keeps its
containers and volumes separate from the development stack.

### 1. Prepare the host

Install Docker Engine with the Compose plugin, Git, and Certbot. Point the
domain's DNS at the host and allow inbound TCP 80 and 443 only. Clone the
repository (for example to `/opt/verity`) and work from its root.

### 2. Configure

```bash
cp .env.production.example .env.production
chmod 600 .env.production
python3 -c "import secrets; print(secrets.token_urlsafe(64))"   # SECRET_KEY
python3 -c "import secrets; print(secrets.token_urlsafe(32))"   # DB_PASSWORD
```

Set `VERITY_SERVER_NAME`, `SECRET_KEY`, and `DB_PASSWORD` in `.env.production`.
Never commit it, and back it up securely. `DB_PASSWORD` initializes the database
role only when the volume is first created; to change it later, run
`ALTER ROLE verity PASSWORD ...` in the database and then update the file.
Optional settings are listed in the example file.

Point Compose at the production files for the rest of this shell session. Plain
`docker compose` commands in that shell then act on production:

```bash
export COMPOSE_FILE=docker-compose.prod.yml COMPOSE_ENV_FILES=.env.production
```

### 3. Obtain a TLS certificate

The `web` container reads certificates from `/etc/letsencrypt/live/<VERITY_SERVER_NAME>/`
on the host (override with `TLS_DIR`). Issue the first certificate before
starting the stack, while port 80 is still free:

```bash
sudo certbot certonly --standalone -d verity.example.com
```

Then switch renewals to the webroot that the container serves, and reload Nginx
after each renewal:

```bash
sudo install -d -m 755 /var/www/letsencrypt
sudo certbot reconfigure --cert-name verity.example.com --webroot -w /var/www/letsencrypt
printf '#!/bin/sh\ncd /opt/verity && docker compose -f docker-compose.prod.yml --env-file .env.production exec -T web nginx -s reload\n' | sudo tee /etc/letsencrypt/renewal-hooks/deploy/reload-verity-web >/dev/null
sudo chmod 755 /etc/letsencrypt/renewal-hooks/deploy/reload-verity-web
sudo certbot renew --dry-run
```

Run `certbot renew --dry-run` after the stack is up; it needs the container
serving port 80.

### Behind another TLS proxy

If another reverse proxy already terminates TLS for the domain (for example a
shared Nginx host, possibly reached over an SSH tunnel, or a CDN in front of
it), skip step 3 and let that proxy forward plain HTTP to the `web` container.
Set in `.env.production`:

```bash
VERITY_TLS=proxy
HTTP_PORT=127.0.0.1:8002      # the port the outer proxy or tunnel connects to
HTTPS_PORT=127.0.0.1:8443     # unused in this mode; keeps host port 443 free
# VERITY_REAL_IP_HEADER=CF-Connecting-IP   # when Cloudflare is in front
```

The container then needs no certificate, and `deploy.sh` refuses an `HTTP_PORT`
that is not on a loopback address: in this mode Nginx trusts the
`X-Forwarded-Proto` and client-address headers it receives. The outer proxy must
serve HTTPS for `VERITY_SERVER_NAME`, forward every path, and set `Host`,
`X-Forwarded-Proto`, and `X-Forwarded-For`:

```nginx
location / {
    proxy_pass http://127.0.0.1:8002;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_read_timeout 180s;
    proxy_buffering off;
    client_max_body_size 2m;
}
```

Rate limits apply per address from `VERITY_REAL_IP_HEADER`. With
`X-Forwarded-For`, that is the address the outer proxy saw; if a CDN sits in
front of it, use the CDN's client header instead, and accept connections at the
outer proxy only from the CDN so the header cannot be forged.

### 4. Start and initialize

```bash
./deploy.sh
docker compose logs --tail=100 backend web
```

`deploy.sh` checks `.env.production` and the certificate, builds the images,
starts the stack, waits for every health check, and makes a test API request
through Nginx. It reports when first-admin setup is still pending. Run
`./deploy.sh --help` for options.

Open `https://verity.example.com`, complete first-admin setup immediately, then
create the first vault and, unless you want self-registration, disable it:

```bash
docker compose exec backend python manage.py shell -c "from django.contrib.auth import get_user_model; from apps.vaults.models import Vault; Vault.objects.get_or_create(slug='workspace', defaults={'name': 'Workspace', 'created_by': get_user_model().objects.filter(is_site_admin=True).first()})"
docker compose exec backend python manage.py shell -c "from apps.accounts.models import SiteSettings; s = SiteSettings.get(); s.registration_enabled = False; s.save()"
docker compose exec backend python manage.py check --deploy
```

`check --deploy` reports `security.W005` and `security.W021` unless you opt in to
`SECURE_HSTS_INCLUDE_SUBDOMAINS` and `SECURE_HSTS_PRELOAD`; enable those only when
every subdomain is HTTPS-only. Do not load demo accounts into production. Then run
the [public access checks](#7-verify-public-access).

### 5. Update, back up, and recover

Startup applies migrations, so an update is:

```bash
./deploy.sh --pull
```

This fast-forwards the checkout, then dumps the running database to
`backups/verity-prod-<time>-<revision>.dump` and checks that the dump can be
read before it changes anything. Copy each dump off the host. If containers do
not become healthy, the script prints their logs and the backup path. Source
rollback alone is not a database rollback; see
[Operations](docs/operations.md#update-a-manual-deployment).

Back up and restore with the commands in [Operations](docs/operations.md#back-up-and-verify)
in a shell where `COMPOSE_FILE`/`COMPOSE_ENV_FILES` are exported as above. A
volume on the same host is not a backup; copy archives and `.env.production`
off the host. `docker compose down` keeps the database volume; `down -v`
deletes it.

The backend container needs outbound internet access only if the optional AI
feature is enabled. Container logs rotate at 5 x 10 MB per service; view them with
`docker compose logs`.

## Public HTTPS deployment

This reference layout targets a Linux host with systemd and Ubuntu-style Nginx
configuration paths (for example Ubuntu 24.04). It uses one HTTPS origin for the
SPA, API, and Django admin, a loopback-only Gunicorn process, and local PostgreSQL.
It does not use containers; see [production with Docker Compose](#production-with-docker-compose)
for the containerized equivalent.

### 1. Prepare the host and domain

Required tools: Git, Python 3.12+ with venv support, Node.js 24/npm, PostgreSQL 16,
Nginx, Certbot, and rsync. Install Node.js 24 using the
[official installation instructions](https://nodejs.org/en/download), then verify
`node --version`. Do not assume the OS's default Node package meets this version.

For the other packages on Ubuntu 24.04:

```bash
sudo apt update
sudo apt install git python3-venv python3-pip postgresql nginx certbot rsync
```

Point the domain's DNS A record to this host. Configure an AAAA record only if IPv6
is also routed and configured. The example Nginx files listen on IPv4; add IPv6
listeners when needed. Permit administrative SSH access and public ports 80/443
through your host/cloud firewall. Keep PostgreSQL 5432, Gunicorn 8000, and the Vite
port closed to public traffic. Port 80 will initially serve certificate challenges
only; application access is enabled after administrator setup and TLS.

Replace `verity.example.com` throughout the example files with your domain and
`REPOSITORY_URL` below with the repository's actual clone URL. No production
hostname is embedded in the application.

### 2. Install code and database

```bash
sudo useradd --system --home-dir /opt/verity --shell /usr/sbin/nologin verity
sudo install -d -o verity -g verity /opt/verity
sudo -u verity git clone REPOSITORY_URL /opt/verity
sudo -u verity python3 -m venv /opt/verity/.venv
sudo -u verity /opt/verity/.venv/bin/pip install -r /opt/verity/backend/requirements.txt
```

Create a database role with a unique password at the prompt, then its database:

```bash
sudo -u postgres createuser --pwprompt verity
sudo -u postgres createdb --owner=verity verity
```

The production database role does not need superuser or database-creation rights.
For tests use a separate database role/environment with createdb permission.

### 3. Configure Django

Create `/opt/verity/backend/.env`, owned by `verity` with mode `600`:

```bash
sudo install -o verity -g verity -m 600 /dev/null /opt/verity/backend/.env
sudoedit /opt/verity/backend/.env
```

Enter the following, replacing the two placeholders and domain:

```ini
SECRET_KEY=REPLACE_WITH_A_GENERATED_RANDOM_KEY
ALLOWED_HOSTS=verity.example.com
CORS_ALLOWED_ORIGINS=https://verity.example.com
TRUST_PROXY_HEADERS=True
DB_NAME=verity
DB_USER=verity
DB_PASSWORD=REPLACE_WITH_THE_DATABASE_ROLE_PASSWORD
DB_HOST=127.0.0.1
DB_PORT=5432
```

Generate the signing key with:

```bash
/opt/verity/.venv/bin/python -c 'import secrets; print(secrets.token_urlsafe(64))'
```

Copy the result into the protected `.env`. This file is for decouple, not a shell
script; do not `source` it. Keep the file out of the public static directories and
back it up securely. Production rejects short/development signing keys and
wildcard/empty allowed hosts. See the [full reference](docs/configuration.md).

The proxy-trust setting is appropriate here because Nginx overwrites forwarded
headers and Gunicorn is only reachable on loopback. Adapt that trust boundary if
adding a CDN or load balancer. Production uses HTTPS redirects, secure cookies,
and HSTS; it will not work correctly over plain public HTTP. These choices follow
the [Django deployment checklist](https://docs.djangoproject.com/en/6.0/howto/deployment/checklist/).

### 4. Initialize data before exposing the app

```bash
cd /opt/verity/backend
sudo -u verity env DJANGO_SETTINGS_MODULE=verity.settings.production /opt/verity/.venv/bin/python manage.py migrate
sudo -u verity env DJANGO_SETTINGS_MODULE=verity.settings.production /opt/verity/.venv/bin/python manage.py seed_data
sudo -u verity env DJANGO_SETTINGS_MODULE=verity.settings.production /opt/verity/.venv/bin/python manage.py collectstatic --noinput
```

Create a site admin using a password prompt (the password is not placed in shell
history). Choose an appropriate username/email in this command:

```bash
sudo -u verity env DJANGO_SETTINGS_MODULE=verity.settings.production /opt/verity/.venv/bin/python manage.py shell -c "from getpass import getpass; from django.core.management import call_command; call_command('ensure_admin', username='admin', email='admin@example.com', password=getpass('New admin password: '))"
```

Django's plain `createsuperuser` command does not set Verity's `is_site_admin` flag;
use the provisioning command above. It does not reset an existing admin password.

On a fresh installation, create the initial vault once (adjust the username if
changed above):

```bash
sudo -u verity env DJANGO_SETTINGS_MODULE=verity.settings.production /opt/verity/.venv/bin/python manage.py shell -c "from django.contrib.auth import get_user_model; from apps.vaults.models import Vault; Vault.objects.get_or_create(slug='workspace', defaults={'name': 'Workspace', 'created_by': get_user_model().objects.get(username='admin', is_site_admin=True)})"
```

For an invitation-only team, disable self-registration before public access:

```bash
sudo -u verity env DJANGO_SETTINGS_MODULE=verity.settings.production /opt/verity/.venv/bin/python manage.py shell -c "from apps.accounts.models import SiteSettings; s = SiteSettings.get(); s.registration_enabled = False; s.save()"
```

Create team accounts through **Users** after login. No invitation emails are sent.
Do not load demo accounts into production.

Run the production configuration check:

```bash
sudo -u verity env DJANGO_SETTINGS_MODULE=verity.settings.production /opt/verity/.venv/bin/python manage.py check --deploy --fail-level WARNING
```

Defaults produce W005/W021 because HSTS subdomain coverage and preload are off.
Enable `SECURE_HSTS_INCLUDE_SUBDOMAINS=True` only when every subdomain supports
HTTPS; decide independently whether to enable `SECURE_HSTS_PRELOAD=True`. The
latter does not submit the domain to a browser preload list. Otherwise record
these two deliberate exceptions; investigate any other warnings.

### 5. Build and serve only public assets

```bash
cd /opt/verity/frontend
sudo -u verity npm ci
sudo -u verity npm run build
sudo install -d -m 755 /var/www/verity /var/www/verity-static
sudo rsync -a --delete --chmod=D755,F644 /opt/verity/frontend/dist/ /var/www/verity/
sudo rsync -a --delete --chmod=D755,F644 /opt/verity/backend/staticfiles/ /var/www/verity-static/
```

These are dedicated deployment directories. Never point the Nginx root at the
repository, backend, virtual environment, or `.env` directory. The `--delete`
commands synchronize only the two public asset directories.

Install the [systemd service](docs/deployment/verity.service):

```bash
sudo cp /opt/verity/docs/deployment/verity.service /etc/systemd/system/verity.service
sudo systemctl daemon-reload
sudo systemctl enable --now verity
sudo systemctl status verity
```

The service uses production settings and sends logs to the journal:

```bash
sudo journalctl -u verity -n 100 --no-pager
```

### 6. Obtain TLS before enabling application traffic

Install the certificate-only [bootstrap configuration](docs/deployment/nginx-bootstrap.conf)
and replace its example domain using `sudoedit`:

```bash
sudo install -d -m 755 /var/www/letsencrypt
sudo cp /opt/verity/docs/deployment/nginx-bootstrap.conf /etc/nginx/sites-available/verity
sudoedit /etc/nginx/sites-available/verity
sudo ln -s /etc/nginx/sites-available/verity /etc/nginx/sites-enabled/verity
sudo nginx -t
sudo systemctl reload nginx
sudo certbot certonly --webroot -w /var/www/letsencrypt -d verity.example.com
```

Substitute your actual domain in the Certbot command as well. Its webroot challenge
requires DNS to reach this server on port 80. The bootstrap site returns 503 for
all non-challenge requests. See the [Certbot webroot documentation](https://eff-certbot.readthedocs.io/en/stable/using.html#webroot).

After the certificate is issued, install the [HTTPS configuration](docs/deployment/nginx.conf)
and replace **every** example domain, including certificate paths:

```bash
sudo cp /opt/verity/docs/deployment/nginx.conf /etc/nginx/sites-available/verity
sudoedit /etc/nginx/sites-available/verity
sudo nginx -t
sudo systemctl reload nginx
sudo certbot renew --dry-run
```

Keep the ACME challenge location for renewals. Verify your Certbot installation
schedules renewals, and add a deploy hook to reload Nginx when certificates renew:

```bash
sudo install -d /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nsystemctl reload nginx\n' | sudo tee /etc/letsencrypt/renewal-hooks/deploy/reload-nginx >/dev/null
sudo chmod 755 /etc/letsencrypt/renewal-hooks/deploy/reload-nginx
```

The sample uses per-IP limits for authentication and AI routes; tune them for
shared networks and your provider budget. It disables proxy buffering for AI
responses and sets a 180-second upstream read timeout. Adjust Gunicorn capacity
and timeouts after measuring your workload. See the
[Nginx proxy reference](https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_buffering).

### 7. Verify public access

Replace the example domain below:

```bash
curl -I http://verity.example.com/
curl -I https://verity.example.com/
curl https://verity.example.com/api/v1/auth/setup/
curl -i https://verity.example.com/api/v1/items/
```

Expect an HTTP→HTTPS redirect, HTTPS 200 for the frontend,
`{"setup_required":false}`, and 401 for unauthenticated item access. If setup is
still required, close application access and complete admin provisioning first.

In a browser, log in, select **Workspace**, create an item type and an item,
reload a deep link such as `/items/`, and confirm that Django admin CSS loads at
`/admin/` if you use that interface. New accounts still require activation and
vault membership. A login screen is the expected public entry point.

Before relying on the installation, test [backup and restore](docs/operations.md),
review [security boundaries](SECURITY.md), and set up monitoring for HTTP errors,
certificate expiry, disk usage, database backups, and any AI provider spending.
