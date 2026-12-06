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

COPY docker/nginx.conf.template /etc/nginx/templates/default.conf.template
COPY --from=build /app/dist /usr/share/nginx/html

EXPOSE 80 443

HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=3 \
    CMD ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1/healthz"]
