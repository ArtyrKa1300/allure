#!/usr/bin/env bash
# Polling статуса деплоя (см. docs/contracts/deploy-contract.md).
# Inputs (env):
#   DEPLOY_API_URL         — base URL Deploy API.
#   SANDBOX_DEPLOY_TOKEN   — Bearer-token (из GitHub Secrets).
#   DEPLOY_ID              — uuid v4 деплоя (из output предыдущего step'а).
# Behavior:
#   GET ${DEPLOY_API_URL}/deploy/${DEPLOY_ID}/status каждые 10 сек, max 30 итераций
#   (300с — покрывает server-side деплой: create_staging ≤150s + healthcheck ≤60s +
#   promote ≤60s = ≤270s). Окно держим в пределах timeout-minutes job'а (расширять
#   под ожидание в очереди бессмысленно — job всё равно убьёт, Codex P2). Если на
#   таймауте деплой ещё в очереди (state=received за per-slug lock'ом) — сообщение
#   это явно отмечает (НЕ провал, просто ждёт).
#   Печатает state-переходы в лог.
#   Exit 0 — success; exit 1 — failed_*; exit 2 — timeout.
#
# Safety:
#   — Без `set -x`.
#   — Без `curl -v`.
#   — Не echo'им DEPLOY_ID, payload, token.

set -e

INTERVAL=10
MAX_ITER=30
LAST_STATE=""

for _ in $(seq 1 "$MAX_ITER"); do
    HTTP_CODE=$(curl -sS \
        -H "Authorization: Bearer ${SANDBOX_DEPLOY_TOKEN}" \
        -o status.json \
        -w "%{http_code}" \
        --max-time 10 \
        "${DEPLOY_API_URL}/deploy/${DEPLOY_ID}/status") || HTTP_CODE="000"

    case "$HTTP_CODE" in
        200) ;;
        401) echo "Polling: 401 unauthorized — токен невалиден"; exit 1 ;;
        403) echo "Polling: 403 forbidden — deploy принадлежит другому пилоту"; exit 1 ;;
        404) echo "Polling: 404 not_found — deploy_id не существует"; exit 1 ;;
        429)
            echo "Polling: 429 rate_limited — обращайся к ответственному"
            sleep "$INTERVAL"
            continue
            ;;
        5*) echo "Polling: HTTP $HTTP_CODE от Deploy API (transient)"; sleep "$INTERVAL"; continue ;;
        000) echo "Polling: сетевой таймаут"; sleep "$INTERVAL"; continue ;;
        *) echo "Polling: неожиданный HTTP $HTTP_CODE"; sleep "$INTERVAL"; continue ;;
    esac

    STATE=$(jq -r '.state' status.json)
    if [[ "$STATE" != "$LAST_STATE" ]]; then
        echo "Deploy state: $STATE"
        LAST_STATE="$STATE"
    fi

    case "$STATE" in
        success)
            echo "Deploy succeeded."
            exit 0
            ;;
        failed_pull|failed_start|failed_healthcheck_rolled_back|failed_healthcheck_no_previous)
            ERROR_CODE=$(jq -r '.error_code // "unknown"' status.json)
            ERROR_DETAIL=$(jq -r '.error_detail // ""' status.json)
            echo "Deploy failed: $STATE ($ERROR_CODE)"
            [[ -n "$ERROR_DETAIL" ]] && echo "Detail: $ERROR_DETAIL"
            exit 1
            ;;
    esac

    sleep "$INTERVAL"
done

# Таймаут. Если деплой всё ещё в очереди (received — ждёт per-slug lock за другим
# деплоем того же slug'а), это НЕ провал: server-side он, скорее всего, завершится
# позже. Под timeout-minutes job'а расширять окно бессмысленно — job всё равно
# убьёт раньше (Codex P2); поэтому здесь только явно сообщаем про очередь.
if [[ "$LAST_STATE" == "received" ]]; then
    echo "Polling timeout ($((MAX_ITER * INTERVAL))s): деплой всё ещё в очереди (received) за другим деплоем того же slug'а."
    echo "  Это НЕ провал — он ждёт per-slug lock и, скорее всего, задеплоится позже. Перезапусти job (Re-run) или дождись."
else
    echo "Polling timeout ($((MAX_ITER * INTERVAL))s) — финальный статус не получен."
fi
exit 2
