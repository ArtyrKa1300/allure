#!/usr/bin/env bash
set -euo pipefail

# Отправка HMAC-подписанного webhook к Deploy API Sandbox-сервера.
# Контракт payload — см. docs/contracts/deploy-contract.md (включая расширение v=2 с
# полем app_env для runtime-секретов).

# Required env: SANDBOX_DEPLOY_TOKEN, IMAGE_REF, SLUG, DEPLOY_API_URL,
#               GITHUB_ACTOR, GITHUB_REPOSITORY, GITHUB_RUN_ID
# Optional env: APP_ENV — runtime-секреты (имя→значение, JSON-object); при наличии
#               payload расширяется полем app_env, а X-Sandbox-Signature-Version → 2.

# app_env приходит через env-переменную APP_ENV, НЕ через CLI-аргумент (значение
# секретное). Defense-in-depth: убирает экспозицию через `ps`/`/proc/cmdline`
# (world-readable) и впечатывание секрета в текст run-скрипта на диске runner'а.
# NB: это НЕ закрывает cross-pilot leak на общем `sandbox-builder` uid —
# `/proc/<pid>/environ` читается тем же uid. Полный фикс — изоляция runner'ов по
# UID (инфра-уровень). См. docs/superpowers/research/aspect-6/runner-secret-isolation.md.
#
# Считываем в неэкспортируемую переменную и unset APP_ENV из окружения, чтобы
# дочерние процессы (в т.ч. 30s `curl`) не наследовали секрет в своём environ.
app_env="${APP_ENV:-}"
unset APP_ENV
if [ $# -gt 0 ]; then
  echo "unknown arg: $1 (app_env передаётся через env-переменную APP_ENV, не флагом)" >&2
  exit 2
fi

: "${SANDBOX_DEPLOY_TOKEN:?need SANDBOX_DEPLOY_TOKEN}"
: "${IMAGE_REF:?need IMAGE_REF}"
: "${SLUG:?need SLUG}"
: "${DEPLOY_API_URL:?need DEPLOY_API_URL}"
: "${GITHUB_ACTOR:?need GITHUB_ACTOR}"
: "${GITHUB_REPOSITORY:?need GITHUB_REPOSITORY}"
: "${GITHUB_RUN_ID:?need GITHUB_RUN_ID}"

# Версия HMAC-контракта (см. docs/contracts/deploy-contract.md). v=1 по умолчанию;
# v=2 — когда задан APP_ENV (runtime-секреты). Обе ссылки (jq --argjson v
# и header X-Sandbox-Signature-Version) идут через эту переменную, чтобы
# остаться согласованными.
if [ -n "$app_env" ]; then
  if ! jq -e 'type == "object"' <<<"$app_env" >/dev/null 2>&1; then
    echo "error: APP_ENV must be a JSON object" >&2
    exit 1
  fi
  PAYLOAD_VERSION=2
else
  PAYLOAD_VERSION=1
fi

# Гигиена tmp-файлов (актуально для локальной отладки; CI runner эфемерный).
trap 'rm -f /tmp/deploy-payload.json /tmp/deploy-response.json' EXIT

TIMESTAMP=$(date +%s)
# uuidgen на ubuntu-latest (uuid-runtime пакет) и macOS по умолчанию выдаёт UUID v4.
# Если будущая версия GitHub Actions runner-image сменит default на v1 — заменить на:
#   NONCE=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen)
NONCE=$(uuidgen | tr 'A-Z' 'a-z')

# Payload. Канонический порядок и состав ключей — single source of truth в
# docs/contracts/deploy-contract.md §3.1 (Canonical payload key order). HMAC считается
# от raw bytes этого тела (sign-raw-body), поэтому ЛЮБАЯ правка порядка или
# состава — breaking change v3 контракта: требует синхронной правки на стороне
# приёмки (infra/aspect-6/deploy-api/) и поднятия номера версии. Без обеих
# сторон — silent breakage у всех пилотников. Lock-test в
# vibecoder-tests/send-deploy-webhook.bats фиксирует порядок на стороне отправки.
# app_env добавляется только в v=2.
if [ "$PAYLOAD_VERSION" = "2" ]; then
  jq -nc \
    --argjson v "$PAYLOAD_VERSION" \
    --argjson ts "$TIMESTAMP" \
    --arg nonce "$NONCE" \
    --arg actor "$GITHUB_ACTOR" \
    --arg repo "$GITHUB_REPOSITORY" \
    --argjson run_id "$GITHUB_RUN_ID" \
    --arg image "$IMAGE_REF" \
    --arg slug "$SLUG" \
    --argjson app_env "$app_env" \
    '{v:$v, timestamp:$ts, nonce:$nonce, actor:$actor, repo:$repo, run_id:$run_id, image_ref:$image, slug:$slug, app_env:$app_env}' \
    > /tmp/deploy-payload.json
else
  jq -nc \
    --argjson v "$PAYLOAD_VERSION" \
    --argjson ts "$TIMESTAMP" \
    --arg nonce "$NONCE" \
    --arg actor "$GITHUB_ACTOR" \
    --arg repo "$GITHUB_REPOSITORY" \
    --argjson run_id "$GITHUB_RUN_ID" \
    --arg image "$IMAGE_REF" \
    --arg slug "$SLUG" \
    '{v:$v, timestamp:$ts, nonce:$nonce, actor:$actor, repo:$repo, run_id:$run_id, image_ref:$image, slug:$slug}' \
    > /tmp/deploy-payload.json
fi

# HMAC-SHA256 от payload по deploy-токену.
SIGNATURE=$(openssl dgst -sha256 -hmac "$SANDBOX_DEPLOY_TOKEN" -binary < /tmp/deploy-payload.json | xxd -p -c 256)

# ВАЖНО: НЕ используем -v и НЕ выводим payload/signature в лог.
# GitHub маскирует $SANDBOX_DEPLOY_TOKEN в выводе, но не маскирует производные.

send_webhook() {
    local attempt="$1"
    HTTP_CODE=$(curl -sS -X POST \
        -H "Content-Type: application/json" \
        -H "X-Sandbox-Signature: sha256=${SIGNATURE}" \
        -H "X-Sandbox-Signature-Version: ${PAYLOAD_VERSION}" \
        --data-binary @/tmp/deploy-payload.json \
        -o /tmp/deploy-response.json \
        -w "%{http_code}" \
        --max-time 30 \
        "${DEPLOY_API_URL}/deploy") || HTTP_CODE="000"
    echo "$HTTP_CODE"
}

CODE=$(send_webhook 1)
if [[ "$CODE" =~ ^5 || "$CODE" == "000" ]]; then
    echo "Deploy API returned $CODE, retrying after 5s..."
    sleep 5
    CODE=$(send_webhook 2)
fi

if [[ "$CODE" != "202" ]]; then
    echo "Deploy webhook failed with HTTP $CODE."
    echo "Response body (sanitized):"
    # Редактируем известные секрет-паттерны: HMAC-сигнатуры, длинные токенообразные строки.
    sed -E \
        -e 's/sha256=[a-f0-9]{64}/sha256=<redacted-hmac>/g' \
        -e 's/(Bearer[[:space:]]+)[A-Za-z0-9._~+/=-]{16,}/\1<redacted-bearer>/g' \
        -e 's/(Authorization:[[:space:]]*Bearer[[:space:]]+)[A-Za-z0-9._~+/=-]{16,}/\1<redacted-bearer>/g' \
        -e 's/("(token|api_key|access_token|deploy_token)"[[:space:]]*:[[:space:]]*")[^"]{8,}(")/\1<redacted-token>\3/g' \
        /tmp/deploy-response.json 2>/dev/null | head -c 500
    echo ""
    exit 1
fi

DEPLOY_ID=$(jq -r '.deploy_id' /tmp/deploy-response.json)
if [[ -z "$DEPLOY_ID" || "$DEPLOY_ID" == "null" ]]; then
    echo "Deploy API did not return deploy_id, aborting."
    exit 1
fi

echo "✓ Deploy webhook отправлен (HTTP $CODE)"

# Экспортируем для следующего step (но НЕ echo'им сам deploy_id)
echo "deploy_id=$DEPLOY_ID" >> "$GITHUB_OUTPUT"
