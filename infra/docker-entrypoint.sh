#!/bin/sh
# docker-entrypoint.sh — renders templates, then starts nginx.
# All runtime writes go to /tmp (tmpfs) — compatible with --read-only rootfs.
set -eu

: "${PORT:=8080}"
: "${SANDBOX_SLUG:=preview}"
export PORT SANDBOX_SLUG

# Create writable dirs in /tmp (tmpfs provided by the platform at runtime).
mkdir -p \
  /tmp/nginx \
  /tmp/nginx_html \
  /tmp/nginx_client_temp \
  /tmp/nginx_proxy_temp \
  /tmp/nginx_fastcgi_temp \
  /tmp/nginx_uwsgi_temp \
  /tmp/nginx_scgi_temp

# Render nginx config into /tmp — substitute only $PORT to avoid clobbering nginx's own $variables.
# We pass the rendered config path to nginx via -c flag (avoids writing to read-only /etc/nginx/).
envsubst '${PORT}' < /etc/nginx/nginx.conf.tpl > /tmp/nginx/nginx.conf

# Render index.html — substitute only $SANDBOX_SLUG.
# Output goes to /tmp/nginx_html/ (via symlink /usr/share/nginx/html -> /tmp/nginx_html).
envsubst '${SANDBOX_SLUG}' < /etc/nginx/index.html.tpl > /tmp/nginx_html/index.html

exec nginx -c /tmp/nginx/nginx.conf -g 'daemon off;'
