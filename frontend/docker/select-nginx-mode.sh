#!/bin/sh
# Installed as /docker-entrypoint.d/15-verity-tls-mode.sh. Runs before the
# image's 20-envsubst-on-templates.sh and picks the server template for
# VERITY_TLS: "nginx" (terminate TLS here) or "proxy" (behind another proxy).
set -eu

case "${VERITY_TLS:-nginx}" in
    nginx) template=nginx.conf.template ;;
    proxy) template=nginx-proxy.conf.template ;;
    *)
        echo "$0: VERITY_TLS must be 'nginx' or 'proxy', not '${VERITY_TLS}'" >&2
        exit 1
        ;;
esac

mkdir -p /etc/nginx/templates
cp "/etc/nginx/verity-templates/$template" /etc/nginx/templates/default.conf.template
echo "$0: VERITY_TLS=${VERITY_TLS:-nginx}, using $template"
