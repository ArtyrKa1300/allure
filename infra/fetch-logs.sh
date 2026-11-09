#!/usr/bin/env bash
# fetch-logs.sh — тянет хвост логов своего контейнера через Deploy API.
# Тонкий HTTPS-клиент: docker logs выполняется на сервере, локально нужны только curl+openssl.
# Usage: ./infra/fetch-logs.sh [N]   (N — число строк, дефолт 200, cap 1000 на сервере)
set -euo pipefail

TAIL="${1:-200}"

# Креды — из локального env-файла проекта, НЕ source (RCE). Парсер НЕЛЬЗЯ хэндроллить
# (Codex round3/4): sync-secrets.sh уже корректно срезает inline-комменты/кавычки/escapes в
# read_env_value (sync-secrets.sh:158) + lookup_env (:300). РЕШЕНИЕ: вынести эти функции в
# общий sourced-хелпер infra/_dotenv.sh; source'ить его И из sync-secrets.sh, И отсюда —
# один парсер без дрейфа. (Сигнатуру lookup_env адаптировать при факторинге: он может
# требовать явный файл-аргумент вместо Pass-1-глобала.)
ENV_FILE="${SANDBOX_ENV_FILE:-.env}"
# shellcheck source=infra/_dotenv.sh
. "$(dirname "$0")/_dotenv.sh"
if [ -f "$ENV_FILE" ]; then
  : "${SANDBOX_DEPLOY_TOKEN:=$(lookup_env SANDBOX_DEPLOY_TOKEN "$ENV_FILE")}"
  : "${SANDBOX_SLUG:=$(lookup_env SANDBOX_SLUG "$ENV_FILE")}"
  : "${DEPLOY_API_URL:=$(lookup_env DEPLOY_API_URL "$ENV_FILE")}"
fi

: "${SANDBOX_DEPLOY_TOKEN:?нужен SANDBOX_DEPLOY_TOKEN (в локальном env-файле проекта)}"
: "${SANDBOX_SLUG:?нужен SANDBOX_SLUG (в локальном env-файле проекта)}"
REPO="${GITHUB_REPOSITORY:-}"
# Fallback: вытащить owner/repo из remote-URL. Только param-expansion, без sed —
# прежний `sed -E '…[^/]+?…'` падал на BSD sed под macOS (RE error: repetition-operator
# operand invalid; `+?` — GNU-only). Покрывает git@host:owner/repo[.git], https://host/owner/repo[.git].
if [ -z "$REPO" ]; then
  _url="$(git config --get remote.origin.url 2>/dev/null || true)"
  _url="${_url%.git}"; _url="${_url%/}"
  _name="${_url##*/}"; _url="${_url%/*}"; _owner="${_url##*[:/]}"
  [ -n "$_owner" ] && [ -n "$_name" ] && REPO="$_owner/$_name"
fi
: "${REPO:?не удалось определить repo — задай GITHUB_REPOSITORY=owner/name или запусти из git-репозитория}"
API="${DEPLOY_API_URL:-https://api.flowwow.co}"
TS="${SANDBOX_LOGS_TS:-$(date +%s)}"

# Portable uuid4 nonce — без хард-зависимости от uuidgen (Codex P2): uuidgen → /proc → openssl.
_uuid4() {
  if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr 'A-Z' 'a-z'; return; fi
  if [ -r /proc/sys/kernel/random/uuid ]; then cat /proc/sys/kernel/random/uuid; return; fi
  local h; h=$(openssl rand -hex 16)
  printf '%s-%s-4%s-%x%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" \
    "$(( (0x${h:16:1} & 0x3) | 0x8 ))" "${h:17:3}" "${h:20:12}"
}
NONCE="${SANDBOX_LOGS_NONCE:-$(_uuid4)}"

BODY=$(printf '{"v": 1, "timestamp": %s, "nonce": "%s", "repo": "%s", "slug": "%s", "tail": %s}' \
  "$TS" "$NONCE" "$REPO" "$SANDBOX_SLUG" "$TAIL")
SIG="sha256=$(printf '%s' "$BODY" | openssl dgst -sha256 -hmac "$SANDBOX_DEPLOY_TOKEN" -r | cut -d' ' -f1)"

if [ "${DRY_RUN:-}" = "1" ]; then
  printf 'X-Sandbox-Signature: %s\n%s\n' "$SIG" "$BODY"
  exit 0
fi

curl -fsS --max-time "${SANDBOX_LOGS_MAX_TIME:-20}" -X POST "$API/v1/projects/$SANDBOX_SLUG/logs" \
  -H "X-Sandbox-Signature: $SIG" \
  -H "X-Sandbox-Signature-Version: 1" \
  -H "Content-Type: application/json" \
  --data "$BODY"
