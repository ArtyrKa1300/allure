# syntax=docker/dockerfile:1-labs
FROM frankescobar/allure-docker-service-ui:7.0.3@sha256:4ebd8b4ef340e74670739c812f5e52ee1ec1baa19b7284639b424494ebe15128 AS ui

FROM frankescobar/allure-docker-service:2.44.0@sha256:dc171ec796d58e133f0258d4934066747434c99bc2e35ff561269b81b27285b1 AS runtime
VOLUME --unset /app/allure-results
USER root
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends nginx \
    && rm -rf /var/lib/apt/lists/* /app/allure-docker-api/static/projects /app/allure-results \
    && ln -s /data/projects /app/allure-docker-api/static/projects \
    && ln -s /data/projects/default/results /app/allure-results \
    && mkdir -p /data \
    && chown 1500:1500 /data
COPY --from=ui /app/ui/ /opt/allure-docker-service-ui/
RUN sed -i 's|<base href="/"/>|<base href="/allure-docker-service-ui/"/>|' /opt/allure-docker-service-ui/index.html
COPY app/sandbox/ /opt/allure-sandbox/
ENV HOME=/tmp \
    TMPDIR=/data/upload.tmp \
    PYTHONDONTWRITEBYTECODE=1 \
    CHECK_RESULTS_EVERY_SECONDS=NONE \
    KEEP_HISTORY=1 \
    KEEP_HISTORY_LATEST=10 \
    JAVA_OPTS="-Xms32m -Xmx256m -XX:ActiveProcessorCount=2 -Djava.io.tmpdir=/data/java.tmp"
USER 1500:1500
WORKDIR /app
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s --start-period=60s --start-interval=2s --retries=3 \
    CMD curl --noproxy '*' -fsS "http://127.0.0.1:${PORT:-8080}/healthz" || exit 1
ENTRYPOINT ["python3.13", "/opt/allure-sandbox/runtime.py"]
