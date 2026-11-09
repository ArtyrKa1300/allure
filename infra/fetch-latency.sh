#!/usr/bin/env bash
# fetch-latency.sh — срез скорости ответов своего проекта через Deploy API.
# Тонкий HTTPS-клиент: считает платформа, локально нужны curl+openssl (jq — только для сводки).
# Usage: ./infra/fetch-latency.sh [ЧАСЫ]   (окно назад от «сейчас»; дефолт 24, диапазон 1..720)
set -euo pipefail

WINDOW_HOURS="${1:-24}"

die() { printf '%s\n' "$*" >&2; exit 1; }

# Диапазон проверяется ДО подписи и отправки. Сервер отвергнет заявку вне 1..720
# как payload_malformed — пилот увидел бы отказ без причины. Ведущие нули отсекаются
# тем же шаблоном намеренно: `024` в JSON-теле — синтаксическая ошибка, а `[ 024 -le 720 ]`
# в bash читает восьмеричное число, то есть тихо меняет запрошенное окно. Четвёртая
# цифра отсекается здесь же, а не сравнением ниже: значение шире 64 бит роняет `[ -le ]`
# в «integer expected» — отказ вышел бы верным, но с лишней строкой, похожей на поломку.
case "$WINDOW_HOURS" in
  ''|*[!0-9]*|0*|????*)
    die "Окно задаётся целым числом часов от 1 до 720 (получено: «${WINDOW_HOURS}»).
Пример: ./infra/fetch-latency.sh 24" ;;
esac
[ "$WINDOW_HOURS" -le 720 ] || die "Окно не больше 720 часов (30 суток) — глубже платформа
статистику не хранит. Запрошено: $WINDOW_HOURS."

# Креды — из локального env-файла проекта, НЕ source (RCE). Парсер общий с sync-secrets.sh
# и fetch-logs.sh (infra/_dotenv.sh): один разбор кавычек, escape'ов и inline-комментов
# без дрейфа между скриптами.
ENV_FILE="${SANDBOX_ENV_FILE:-.env}"
# shellcheck source=infra/_dotenv.sh
. "$(dirname "$0")/_dotenv.sh"
if [ -f "$ENV_FILE" ]; then
  : "${SANDBOX_DEPLOY_TOKEN:=$(lookup_env SANDBOX_DEPLOY_TOKEN "$ENV_FILE")}"
  : "${SANDBOX_SLUG:=$(lookup_env SANDBOX_SLUG "$ENV_FILE")}"
  : "${DEPLOY_API_URL:=$(lookup_env DEPLOY_API_URL "$ENV_FILE")}"
fi

# Проверка своими руками, а не через `${VAR:?...}`: тот печатает сообщение с префиксом
# «script.sh: line 31:», и пилот читает его как поломку скрипта, а не как «не хватает
# настройки». Здесь — одна понятная строка и код возврата 1.
[ -n "${SANDBOX_DEPLOY_TOKEN:-}" ] || die "Не найден SANDBOX_DEPLOY_TOKEN — деплой-токен проекта.
Он лежит в локальном env-файле проекта (${ENV_FILE}); если файла нет — скопируй .env.example
и вставь токен со страницы /me админки Песочницы."
[ -n "${SANDBOX_SLUG:-}" ] || die "Не найден SANDBOX_SLUG — имя проекта в Песочнице.
Оно задаётся в локальном env-файле проекта (${ENV_FILE}) рядом с деплой-токеном."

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
[ -n "$REPO" ] || die "Не удалось определить репозиторий — задай GITHUB_REPOSITORY=owner/name
или запусти скрипт из каталога git-репозитория проекта."

API="${DEPLOY_API_URL:-https://api.flowwow.co}"
TS="${SANDBOX_LATENCY_TS:-$(date +%s)}"

# Portable uuid4 nonce — без хард-зависимости от uuidgen: uuidgen → /proc → openssl.
_uuid4() {
  if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr 'A-Z' 'a-z'; return; fi
  if [ -r /proc/sys/kernel/random/uuid ]; then cat /proc/sys/kernel/random/uuid; return; fi
  local h; h=$(openssl rand -hex 16)
  printf '%s-%s-4%s-%x%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" \
    "$(( (0x${h:16:1} & 0x3) | 0x8 ))" "${h:17:3}" "${h:20:12}"
}
NONCE="${SANDBOX_LATENCY_NONCE:-$(_uuid4)}"

BODY=$(printf '{"v":1,"timestamp":%s,"nonce":"%s","repo":"%s","slug":"%s","window_hours":%s}' \
  "$TS" "$NONCE" "$REPO" "$SANDBOX_SLUG" "$WINDOW_HOURS")
SIG="sha256=$(printf '%s' "$BODY" | openssl dgst -sha256 -hmac "$SANDBOX_DEPLOY_TOKEN" -r | cut -d' ' -f1)"

if [ "${DRY_RUN:-}" = "1" ]; then
  printf 'X-Sandbox-Signature: %s\n%s\n' "$SIG" "$BODY"
  exit 0
fi

# Тело и код ответа одним вызовом, без временного файла: `-f` здесь не годится — он
# глотает тело ошибки, а именно в нём приезжает причина отказа (`latency_rate_limited`,
# `slug_not_owned`, `no_logs`). Хвост `\n<код>` отрезается parameter expansion'ом,
# чтобы не звать sed/head (BSD и GNU расходятся ровно на таких мелочах).
RESPONSE=$(curl -sS --max-time "${SANDBOX_LATENCY_MAX_TIME:-30}" \
  -X POST "$API/v1/projects/$SANDBOX_SLUG/latency" \
  -H "X-Sandbox-Signature: $SIG" \
  -H "X-Sandbox-Signature-Version: 1" \
  -H "Content-Type: application/json" \
  --data "$BODY" \
  -w $'\n%{http_code}') || die "Deploy API недоступен: запрос не дошёл или оборвался по таймауту.
Проверь сеть и адрес $API, затем повтори."
CODE="${RESPONSE##*$'\n'}"
BODY_OUT="${RESPONSE%$'\n'*}"

if [ "$CODE" != "200" ]; then
  case "$CODE" in
    401|403) printf '%s\n' "Платформа не приняла запрос (HTTP $CODE): токен невалиден либо проект
принадлежит другому пилоту. Проверь SANDBOX_DEPLOY_TOKEN и SANDBOX_SLUG в ${ENV_FILE}." >&2 ;;
    404)     printf '%s\n' "Платформа не знает такого проекта (HTTP 404): проверь SANDBOX_SLUG
в ${ENV_FILE}. Если slug верный — обратись к ответственному за платформу." >&2 ;;
    429)     printf '%s\n' "Слишком часто (HTTP 429): срез можно запрашивать раз в 10 секунд.
Подожди и повтори." >&2 ;;
    503)     printf '%s\n' "Платформа не может посчитать это окно (HTTP 503): данных за него нет
(логи за период недоступны). Попробуй окно короче — например, ./infra/fetch-latency.sh 6." >&2 ;;
    *)       printf '%s\n' "Платформа ответила HTTP $CODE." >&2 ;;
  esac
  printf '%s\n' "$BODY_OUT" >&2
  exit 1
fi

# Сводка — только если есть jq (он и так в зависимостях шаблона, см. start.sh). Нет —
# не повод терять ответ: полный JSON печатается ниже в любом случае.
#
# Результат собирается в переменную, а не льётся сразу в stdout: под `set -euo pipefail`
# упавший jq оборвал бы скрипт на середине сводки, и пилот не увидел бы даже полного
# JSON — ровно того, ради чего сводка и вторична. Отказ здесь помечается строкой и не
# отменяет вывод ответа.
if command -v jq >/dev/null 2>&1; then
  # Каждое обращение к полю обёрнуто в `g()`: тело соседнего контура едет к пилоту
  # как есть, без белого списка полей, и машина на более старом образе вправе прислать
  # элемент без части ключей. Сводка на этом падать не должна — «—» вместо числа.
  if SUMMARY=$(printf '%s' "$BODY_OUT" | jq -r '
    def g(f): (try f catch null);
    def n(f): (g(f) // "—" | tostring);
    def ge(f): (if g(f) == true then "≥" else "" end);
      "Проект: \(n(.slug))",
      "Окно:   \(n(.window.from)) — \(n(.window.to))  (UTC)",
      ""
    , ( (g(.contours) // [])[] |
        if g(.status) == "ok" then
            "Контур \(n(.contour)): \(n(.totals.requests)) запросов, "
          + "p50 \(ge(.totals.p50_ms_at_least))\(n(.totals.p50_ms)) мс, "
          + "p95 \(ge(.totals.p95_ms_at_least))\(n(.totals.p95_ms)) мс, "
          + "p99 \(ge(.totals.p99_ms_at_least))\(n(.totals.p99_ms)) мс, "
          + "максимум \(n(.totals.max_ms)) мс",
          "  ответы: 2xx \(n(.totals.by_status["2xx"])), 4xx \(n(.totals.by_status["4xx"])), "
          + "5xx \(n(.totals.by_status["5xx"]))",
          ( if g(.coverage.partial) == true then
              "  ⚠️ данных за всё окно у платформы НЕТ (partial): посчитано только "
              + "\(n(.coverage.covered_from)) — \(n(.coverage.covered_until))"
            else empty end ),
          ( if g(.overflow) == true then
              "  ⚠️ маршрутов было слишком много — часть учтена только в __other__"
            else empty end ),
          ( if (g(.static.requests) // 0) > 0 then
              "  статика (отдельно от чисел выше): \(n(.static.requests)) запросов, "
              + "p95 \(ge(.static.p95_ms_at_least))\(n(.static.p95_ms)) мс, "
              + "максимум \(n(.static.max_ms)) мс"
            else empty end ),
          "  самые медленные маршруты:",
          ( ((g(.routes) // [])[0:5][] |
              "    \(n(.max_ms)) мс макс. / \(n(.avg_ms)) мс сред., \(n(.requests)) запр., "
              + "4xx \(n(.c4xx)), 5xx \(n(.c5xx))  \(n(.route))" )
            // "    (список маршрутов пуст)" )
        elif g(.status) == "absent" then
          "Контур \(n(.contour)): проект здесь не публиковался"
        else
          "Контур \(n(.contour)): срез недоступен (\(n(.error)))"
        end )
    , ""
    , ( (g(.notes) // [])[] | "ℹ️  \(.)" )
  '); then
    printf '%s\n\n' "$SUMMARY"
  else
    printf '%s\n' "Сводку построить не удалось (ответ разобран не полностью) — ниже полный JSON." >&2
  fi
fi

# Полный ответ — как есть, без фильтрации: сводка выше показывает главное, разбор
# нештатного случая идёт по этому JSON.
printf '%s\n' "$BODY_OUT"
