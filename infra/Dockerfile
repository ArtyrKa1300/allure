# syntax=docker/dockerfile:1
# vibecoder hello-world — nginxinc/nginx-unprivileged:1.27-alpine serving static HTML.
# Runs as non-root (uid 1500), listens on $PORT (default 8080).
# Renders index.html from SANDBOX_SLUG at container startup.
# Compatible with --read-only rootfs + --cap-drop=ALL (all writes go to /tmp tmpfs).

FROM nginxinc/nginx-unprivileged:1.27-alpine

# Install gettext (envsubst) and curl (healthcheck).
USER root
# hadolint ignore=DL3018
RUN apk add --no-cache gettext curl \
    && rm -f /etc/nginx/conf.d/default.conf /etc/nginx/nginx.conf \
    && rm -rf /usr/share/nginx/html \
    && ln -s /tmp/nginx_html /usr/share/nginx/html

# Templates stored in /etc/nginx/ — readable at runtime, outside the writable html root.
COPY infra/nginx.conf.tpl       /etc/nginx/nginx.conf.tpl
COPY app/index.html.tpl         /etc/nginx/index.html.tpl
COPY infra/docker-entrypoint.sh /docker-entrypoint.sh
RUN chmod +x /docker-entrypoint.sh

# Pilot containers run как UID 1500 (matches host /opt/sandbox/projects/<slug>/data
# owner). Sandbox-сервер enforces `--user=1500:1500` через `docker run` независимо
# от этого Dockerfile. USER здесь — для local dev parity: `docker run` без
# --user override использует тот же UID, что и production. См.
# docs/contracts/safety-rules.md §11.
USER 1500

# Slug печётся в образ build-time'ом (deploy.yml передаёт --build-arg = имя репо):
# платформа НЕ инжектит SANDBOX_SLUG в контейнер в runtime, и без этого entrypoint
# упал бы на дефолт "preview" → first-deploy страница показала бы не ту папку.
# Runtime-env (если сервер когда-нибудь начнёт его передавать) переопределит.
ARG SANDBOX_SLUG=preview
ENV SANDBOX_SLUG=${SANDBOX_SLUG}

EXPOSE 8080

# start-interval покрывает старт (первая проверка — только через interval, а контейнер
# в статусе `starting` Traefik не маршрутизирует → окно 404), interval=30s держит
# постоянный фон низким: на сервере таких контейнеров сотня. Docker 25+.
HEALTHCHECK --interval=30s --timeout=3s --start-period=60s --start-interval=2s --retries=3 \
  CMD curl -fsS "http://localhost:${PORT:-8080}/healthz" || exit 1

ENTRYPOINT ["/docker-entrypoint.sh"]
