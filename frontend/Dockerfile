# Verity frontend images.
#
#   dev   Vite dev server with hot reload; used by docker-compose.yml.
#   prod  Nginx serving the built SPA and reverse-proxying the API, Django admin
#         and static files; the default build target, used by
#         docker-compose.prod.yml.

# Node.js 24 is the LTS line used by CI; keep them in step.
FROM node:24-alpine AS deps

WORKDIR /app

# Install dependencies first so the layer is cached across source changes.
COPY package.json package-lock.json ./
RUN npm ci


FROM deps AS dev

# Application source (shadowed by a bind mount in development).
COPY . .

EXPOSE 5173

# Bind to 0.0.0.0 so the dev server is reachable from outside the container.
CMD ["npm", "run", "dev", "--", "--host", "0.0.0.0"]


FROM deps AS build

COPY . .
RUN npm run build


FROM nginx:1.31-alpine AS prod

# Only VERITY_* variables are substituted into the config template, so Nginx's
# own $variables are left alone.
ENV NGINX_ENVSUBST_FILTER=^VERITY_

# VERITY_TLS selects the server template at startup: "nginx" terminates TLS
# with a Let's Encrypt certificate, "proxy" serves plain HTTP behind another
# TLS-terminating proxy. See frontend/docker/select-nginx-mode.sh.
ENV VERITY_TLS=nginx \
    VERITY_REAL_IP_HEADER=X-Forwarded-For

COPY docker/nginx-http.conf /etc/nginx/conf.d/00-verity-http.conf
COPY docker/nginx-app.conf /etc/nginx/verity-app.conf
COPY docker/nginx.conf.template docker/nginx-proxy.conf.template /etc/nginx/verity-templates/
COPY docker/select-nginx-mode.sh /docker-entrypoint.d/15-verity-tls-mode.sh
COPY --from=build /app/dist /usr/share/nginx/html

EXPOSE 80 443

HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=3 \
    CMD ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1/healthz"]
