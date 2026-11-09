#!/usr/bin/env bash
set -euo pipefail

# vibecoder sync-secrets.sh — синхронизация .env → GitHub Actions Secrets
# текущего репо + триггер деплоя через push в main.
#
# Pipeline (ВСЯ preflight ДО любой мутации Secrets — см. Codex review на
# sandbox-admin#17, P1 #3):
#   1. REPO определён через gh CLI.
#   2. Owner guard: репозиторий принадлежит тому, кто запустил скрипт.
#   3. File check: .env существует.
#   4. Preflight git state: на main, working tree чистая (allowlist:
#      runtime-secrets.txt + .env.example deletion), HEAD == origin/main.
#   5. Collect: прочитать .env, парсить dotenv-совместимо, собрать в
#      associative array; валидировать non-empty для каждого ключа
#      (после strip inline comments + unquoting).
#   6. Если хоть один key с empty value — exit 1 ДО `gh secret set`.
#   7. Regenerate runtime-secrets.txt из .env (filter blacklist).
#   8. Mutate: для каждого собранного (key, value) — pipe value через
#      stdin в `gh secret set` (НЕ --body: plaintext не должен попадать
#      в args / ps / shell-trace).
#   9. Если хоть один gh secret set провалился — exit 1, деплой не
#      запускаем (Secrets частично обновлены, помощь в runbook'е).
#  10. Commit (subject зависит от staged content: manifest update /
#      onboarding finalization / просто rotation) + push.
#
# Порядок шагов 1–3 — не косметика (Codex review PR #222, раунд 3). Owner guard
# стоит ПЕРЕД file check'ом, потому что env-файл владельца соавтору не передаётся
# by design (это его личный SANDBOX_DEPLOY_TOKEN, один на все проекты). Пока
# file check шёл первым, соавтор получал «.env не найден» и никогда не доходил до
# отказа про роль — а доки (AGENTS.md инвариант 11, troubleshooting «деплой висит
# в queued») различают роль и транзиентный сбой ИМЕННО по тексту отказа, и любой
# другой текст читают как «повтори». Соавтор гонял по кругу скрипт, который не
# может отработать, и не мог назвать владельцу, что тому надо провижинить runner.
# Инвариант: ДО guard'а не должно стоять ни одной проверки, которую соавтору
# нечем пройти. Шаг 1 этому не противоречит: `gh repo view` работает
# у любого коллаборатора со своим gh auth.
#
# Filter policy: все непустые ключи из .env синкаются, кроме GitHub-
# reserved (GITHUB_*/ACTIONS_*/RUNNER_*) — на них API падает с 422, нет
# смысла даже пытаться. Если хочешь exclude'нуть свой ключ — не клади его
# в .env, или wrap'ни в локальный .envrc/direnv.

# gh временами отдаёт транзиентный сбой (HTTP 401 «Requires authentication» /
# 5xx) при череде вызовов подряд — secondary rate-limit, не реальная потеря auth.
# Ретраим чтение репо до 3 раз с backoff, прежде чем считать это ошибкой.
REPO=""
for _attempt in 1 2 3; do
  REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null) && [[ -n "$REPO" ]] && break
  [[ "$_attempt" -lt 3 ]] && sleep "$_attempt"
done
if [[ -z "$REPO" ]]; then
  echo "❌ Не могу определить текущий репо. Возможные причины:"
  echo "   - ты не в директории git-репо (cd <slug>)"
  echo "   - нет доступа к сети (gh не может связаться с GitHub)"
  echo "   - gh CLI не авторизован: gh auth login"
  echo "   (это уже после 3 попыток с backoff — если gh auth status OK,"
  echo "    просто запусти ./infra/sync-secrets.sh ещё раз: скрипт идемпотентен.)"
  exit 1
fi

# --- owner guard ---
# Не косметика. Если коллаборатор личного репо всё же может управлять Actions
# Secrets, то запуск этого скрипта соавтором перезапишет SANDBOX_DEPLOY_TOKEN
# репозитория его личным токеном. Дальше webhook придёт от его имени, Deploy API
# сверит владельца slug'а с владельцем токена и отобьёт деплой slug_not_owned 403
# — у всех, включая владельца, пока секрет не восстановят.
#
# Логин не определился — отказ, а не пропуск: гвард без входных данных обязан
# закрываться, иначе первый же сбой gh открывает перезапись Secrets кому угодно.
#
# tr, а не ${ME,,}: macOS несёт bash 3.2, где такой раскрыв — «bad substitution»
# (та же причина, что у parallel-arrays ниже).
#
# Проверяется ФОРМА логина, а не только код возврата: `gh api … --jq` на
# HTTP-ошибке НЕ применяет фильтр — копирует СЫРОЕ тело ответа в STDOUT и выходит
# ≠0, `2>/dev/null` глушит лишь stderr. Без проверки формы ME становился блобом
# {"message":"Requires authentication",…}, ветка «логин не определён» была мёртвой,
# а владельцу печаталось «репозиторий принадлежит …, ты — {"message":…}». Ровно
# эта грабля описана ниже про RUNNER_LABELS (онбординг-инцидент 2026-06).
# Ретрай 3× с backoff — как у gh repo view выше: транзиентный 401 = rate-limit.
is_gh_login() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]
}

ME=""
for _attempt in 1 2 3; do
  _login=$(gh api user --jq .login 2>/dev/null) && is_gh_login "$_login" && ME="$_login" && break
  [[ "$_attempt" -lt 3 ]] && sleep "$_attempt"
done
if [[ -z "$ME" ]]; then
  echo "❌ Не понял, под каким GitHub-аккаунтом ты работаешь (gh api user)."
  echo "   Проверь: gh auth status — там видно, залогинен ли ты."
  echo "   Если нет — сделай gh auth login и запусти ./infra/sync-secrets.sh снова."
  echo "   GitHub Secrets ещё не тронуты."
  exit 1
fi
# REPO пришёл из того же gh, а его ретрай-цикл проверяет только -n: на HTTP-ошибке
# в REPO осталось бы тело ответа, и «владелец» превратился бы в мусор до первого
# слэша. Проверяем форму, прежде чем сравнивать и прежде чем показать пилоту.
REPO_OWNER="${REPO%%/*}"
if ! is_gh_login "$REPO_OWNER"; then
  echo "❌ Не понял, кому принадлежит репозиторий — GitHub ответил неожиданно."
  echo "   Обычно это транзиентный сбой: запусти ./infra/sync-secrets.sh ещё раз."
  echo "   Если повторяется — проверь gh auth status. GitHub Secrets ещё не тронуты."
  exit 1
fi
# Владелец-организация: логин организации не совпадёт ни с одним человеческим, и
# прежнее сравнение отказывало ВСЕМ, включая владельца проекта (spec 2026-09-08).
# Право на операцию доказывается admin-правами на репозиторий. Один запрос на
# оба поля, а не два: соседние вызовы выше (gh repo view, gh api user) ретраят
# транзиентный 401/secondary rate-limit 3× с backoff, а без своего ретрая этот
# вызов стал бы третьим-четвёртым подряд без защиты — владелец org-репозитория
# получал бы «репозиторий не твой» на ровном транзиентном сбое, а AGENTS.md и
# troubleshooting.md по ЭТОЙ фразе как раз велят агенту пилота закрыть кейс и
# не повторять запуск. Ретрай 3× с backoff — тот же паттерн, что и у соседей.
# Форма проверяется по ОБОИМ полям (owner.type ∈ {Organization,User},
# permissions.admin ∈ {true,false}): на HTTP-ошибке `--jq` печатает тело в
# stdout вместо отфильтрованного значения, и хотя бы одно поле не пройдёт форму.
is_owner_type() { [[ "$1" == "Organization" || "$1" == "User" ]]; }
is_bool_str() { [[ "$1" == "true" || "$1" == "false" ]]; }

if [[ "$(printf '%s' "$ME" | tr '[:upper:]' '[:lower:]')" \
   != "$(printf '%s' "$REPO_OWNER" | tr '[:upper:]' '[:lower:]')" ]]; then
  _owner_type=""
  _is_admin=""
  for _attempt in 1 2 3; do
    _owner_info=$(gh api "repos/${REPO}" --jq '.owner.type, .permissions.admin' 2>/dev/null) || _owner_info=""
    _candidate_type=$(printf '%s\n' "$_owner_info" | sed -n '1p')
    _candidate_admin=$(printf '%s\n' "$_owner_info" | sed -n '2p')
    is_owner_type "$_candidate_type" && is_bool_str "$_candidate_admin" && \
      _owner_type="$_candidate_type" && _is_admin="$_candidate_admin" && break
    [[ "$_attempt" -lt 3 ]] && sleep "$_attempt"
  done
  if [[ -z "$_owner_type" ]]; then
    echo "❌ Не понял, кто и как управляет этим репозиторием — GitHub ответил неожиданно."
    echo "   Обычно это транзиентный сбой: запусти ./infra/sync-secrets.sh ещё раз."
    echo "   Если повторяется — проверь gh auth status. GitHub Secrets ещё не тронуты."
    exit 1
  elif [[ "$_owner_type" == "Organization" && "$_is_admin" == "true" ]]; then
    echo "→ Репозиторием владеет организация ${REPO_OWNER}, у тебя admin — продолжаю."
    echo "   ⚠️  Три следствия, о которых лучше знать заранее:"
    echo "   1) метки runner'а пинятся ниже, иначе деплой уедет на runner'ы организации;"
    echo "   2) образ проекта сменил владельца в ghcr.io — пакету нужен доступ Read для"
    echo "      flowwow-sandbox, иначе платформа не сможет его скачать;"
    echo "   3) секреты проекта и runner доступны всем админам репозитория в организации."
  else
    echo "❌ Ключи проекта синхронизирует владелец репозитория — а этот репозиторий не твой."
    echo "   Репозиторий принадлежит ${REPO_OWNER}, ты — ${ME}."
    echo "   Похоже, ты соавтор проекта: ключи и деплой остаются за владельцем."
    echo "   Нужен новый ключ — попроси владельца добавить его и запустить синхронизацию."
    # Runner называем ОТДЕЛЬНОЙ строкой. За этой же границей стоит провижининг
    # self-hosted runner'а, и приходят сюда чаще всего именно из-за него: и AGENTS.md
    # (инвариант 11), и troubleshooting.md на «деплой висит в queued» велят агенту
    # запустить эту команду. Соавтор её запустит, получит отказ про КЛЮЧИ — и не
    # сможет назвать владельцу, что тому нужно сделать, потому что про runner здесь
    # не было сказано ни слова.
    echo "   Деплой висит в 'queued' (нет online runner'а) — причина та же: runner"
    echo "   провижинит эта же команда, и запустить её может только владелец."
    echo "   Передай ему: «запусти ./infra/sync-secrets.sh» — очередной queued-job"
    echo "   подхватится сам."
    echo "   GitHub Secrets ещё не тронуты."
    exit 1
  fi
fi

# --- File check ---
# СТРОГО после owner guard'а: у соавтора env-файла нет by design, и до правки
# именно эта проверка перехватывала его первой (см. «Порядок шагов» вверху).
if [[ ! -f .env ]]; then
  echo "❌ .env не найден. Запусти ./infra/start.sh — он создаст .env из шаблона."
  exit 1
fi

# --- Preflight: git state -----------------------------------------------------
# ВСЕ git-проверки ДО любого `gh secret set`. Сообщения говорят явно «GitHub
# Secrets ещё не тронуты» — пилотник знает что повторный запуск идемпотентен.

current_branch=$(git symbolic-ref --short HEAD 2>/dev/null || echo "")
if [[ "$current_branch" != "main" ]]; then
  echo "❌ Ты на ветке '${current_branch:-(detached HEAD)}', а не на main."
  echo "  Деплой запускается только с main. Переключись (git checkout main &&"
  echo "  git pull --ff-only) и повтори ./infra/sync-secrets.sh."
  echo "  GitHub Secrets ещё не тронуты."
  echo "  Или попроси агента: «обнови ключи в проде» — он разрулит."
  exit 1
fi

dirty_other=$(git status --porcelain | grep -vE '^(.{2} runtime-secrets\.txt|(D[ D]|[ D]D) \.env\.example)$' || true)
if [[ -n "$dirty_other" ]]; then
  echo "❌ В working tree есть незакомиченные изменения (помимо разрешённых runtime-secrets.txt + D .env.example):"
  echo "$dirty_other" | sed 's/^/  /'
  echo "  Закомить или откатай их перед деплоем ключей."
  echo "  GitHub Secrets ещё не тронуты."
  echo "  Или попроси агента: «обнови ключи в проде» — он разрулит."
  exit 1
fi

echo "→ Проверяю состояние main относительно origin..."
if ! git fetch origin >/dev/null 2>&1; then
  echo "❌ Не удалось fetch'нуть origin (нет network / нет прав на репо)."
  echo "  Проверь подключение и доступ. GitHub Secrets ещё не тронуты."
  exit 1
fi
local_sha=$(git rev-parse HEAD)
origin_sha=$(git rev-parse origin/main)
if [[ "$local_sha" != "$origin_sha" ]]; then
  echo "❌ Local main не синхронизирован с origin/main."
  echo "    local:  $local_sha"
  echo "    origin: $origin_sha"
  echo "  Подтяни origin (git pull --ff-only) ИЛИ запушь свои изменения отдельным PR,"
  echo "  потом повтори ./infra/sync-secrets.sh. GitHub Secrets ещё не тронуты."
  echo "  Или попроси агента: «обнови ключи в проде» — он разрулит."
  exit 1
fi

echo "→ Синхронизация .env → GitHub Secrets для $REPO"

# Shared dotenv parser: DECL_RE, read_env_value(), lookup_env(key, file).
# shellcheck source=infra/_dotenv.sh
. "$(dirname "$0")/_dotenv.sh"

# Dotenv declaration regex импортирован из _dotenv.sh (DECL_RE).
# Manifest contract в _parse-manifest.sh strict: имя key должно начинаться с
# uppercase letter, поэтому здесь не loosen'им до underscore/lowercase prefix —
# но добавляем warning ниже для skipped lines, чтобы pilot не делал silent debug.
# Group 2 — key, group 3 — raw value.

# Совпадает с DECL_RE-частью до `=` (без anchored end) — используется
# regenerate_manifest. Должен оставаться aligned с DECL_RE, иначе sync и
# manifest разойдутся (sync обновит GH Secrets, но deploy workflow не увидит
# key в manifest → silent partial deploy). См. Codex P1 review на этом PR.
DECL_RE_KEY='^[[:space:]]*(export[[:space:]]+)?[A-Z][A-Z0-9_]{0,63}[[:space:]]*='

# Перегенерирует runtime-secrets.txt из .env, отфильтровав системные имена.
regenerate_manifest() {
  local manifest_path="runtime-secrets.txt"
  local excluded_re='^(SANDBOX_|GITHUB_|RUNNER_|CI$|PATH$|HOME$|USER$|SHELL$)'

  {
    cat <<'HEADER'
# Auto-generated by ./infra/sync-secrets.sh — do not edit manually.
# Names of runtime secrets that this prototype needs at runtime.
# Values live in your local .env (Класс B) and are pushed to GitHub Actions
# Secrets via sync-secrets.sh. Sandbox-server reads them from payload v=2 and
# writes to /opt/sandbox/projects/<slug>/.env (chmod 600).
#
# After editing your .env, run: ./infra/sync-secrets.sh
HEADER

    if [ -f .env ]; then
      grep -E "$DECL_RE_KEY" .env \
        | sed -E 's/^[[:space:]]*(export[[:space:]]+)?//; s/[[:space:]]*=.*//' \
        | grep -Ev "$excluded_re" \
        | sort -u \
        || true
    fi
  } > "$manifest_path"
}

ADDED=0
SKIPPED=0
EMPTY=0
MISSING_KEYS=()
# Parallel indexed arrays (bash 3.2-compat: macOS default bash не имеет
# `declare -A`). KEYS[i] paired с VALUES[i]; duplicates ok (last overwrite
# wins on the GH Secrets side — `gh secret set` идемпотентен).
KEYS=()
VALUES=()

# Pass 1 — collect + validate (без gh secret set).
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%$'\r'}"
  [[ -z "$line" ]] && continue
  [[ "$line" =~ ^[[:space:]]*# ]] && continue
  if [[ ! "$line" =~ $DECL_RE ]]; then
    # Не пустая, не комментарий, но и не valid declaration — warn для debug.
    # Печатаем ТОЛЬКО prefix до `=` (макс. 32 char) чтобы не leak'нуть value.
    warn_prefix="${line%%=*}"
    [[ "$line" != *"="* ]] && warn_prefix="(malformed line)"
    echo "  ⚠ skipped: ключ '${warn_prefix:0:32}' не соответствует UPPER_SNAKE_CASE convention (^[A-Z][A-Z0-9_]*=)"
    continue
  fi
  key="${BASH_REMATCH[2]}"
  raw_value="${BASH_REMATCH[3]}"

  case "$key" in
    GITHUB_*|ACTIONS_*|RUNNER_*)
      echo "  ✗ skipped $key (зарезервировано GitHub Actions, нельзя установить как secret)"
      SKIPPED=$((SKIPPED + 1))
      continue
      ;;
  esac

  value=$(read_env_value "$raw_value")
  if [[ -z "$value" ]]; then
    MISSING_KEYS+=("$key")
    EMPTY=$((EMPTY + 1))
    continue
  fi
  KEYS+=("$key")
  VALUES+=("$value")
done < .env

# Если есть empty/missing — abort ДО gh secret set.
if [[ "$EMPTY" -gt 0 ]]; then
  echo ""
  echo "❌ $EMPTY секрет(ов) с пустым значением в .env:"
  printf '    %s\n' "${MISSING_KEYS[@]}"
  echo "  Деплой не запускаем, GitHub Secrets ещё не тронуты."
  echo "  Заполни/исправь значения в .env и запусти ./infra/sync-secrets.sh снова."
  echo "  Или попроси агента: «обнови ключи в проде» — он разрулит."
  exit 1
fi

regenerate_manifest && echo "→ Перегенерирован runtime-secrets.txt"

# set_secret_retry KEY VALUE — залить один секрет, ретраем транзиентный сбой gh
# (тот же 401/secondary-rate-limit, что и при gh repo view выше). Stdin нельзя
# переиспользовать между попытками, поэтому пайпим value заново на каждой.
set_secret_retry() {
  local key="$1" value="$2" attempt
  for attempt in 1 2 3; do
    if printf '%s' "$value" | gh secret set "$key" --repo "$REPO" >/dev/null 2>&1; then
      return 0
    fi
    [[ "$attempt" -lt 3 ]] && sleep "$attempt"
  done
  return 1
}

# Pass 2 — mutate. Итерируем по индексу parallel arrays (bash 3.2-compat).
FAILED=0
for i in "${!KEYS[@]}"; do
  key="${KEYS[$i]}"
  value="${VALUES[$i]}"
  if set_secret_retry "$key" "$value"; then
    echo "  ✓ $key updated"
    ADDED=$((ADDED + 1))
  else
    echo "  ✗ failed to set $key (gh ошибка — auth, branch protection или зарезервированное имя)"
    FAILED=$((FAILED + 1))
  fi
done

echo ""
echo "Готово: $ADDED обновлено, $SKIPPED пропущено (зарезервировано), $FAILED не удалось."

if [[ "$FAILED" -gt 0 ]]; then
  echo ""
  echo "❌ $FAILED секрет(ов) не удалось обновить в GitHub Secrets."
  echo "  Деплой не запускаем — Secrets частично обновлены (первые $ADDED ключей)."
  echo "  Проверь gh auth status / branch protection / резервированные имена,"
  echo "  потом запусти ./infra/sync-secrets.sh снова — 'gh secret set' идемпотентен."
  exit 1
fi

# --- Runner provisioning preflight (deploy-overlay) ---------------------------
# Деплой (push ниже) запускается на self-hosted runner. Если у репо НЕТ ни одного
# ЗАРЕГИСТРИРОВАННОГО runner'а — деплой повиснет в queued навсегда. Провижиним
# здесь: deploy-токен уже в .env (валиден), и этот же push триггерит деплой.
# Водораздел — НАЛИЧИЕ регистрации, не online-статус: sync зовётся многократно
# (каждый новый ключ); рутинная ротация не должна дёргать здоровый runner
# (re-provision снёс бы его через --replace) или падать из-за зомби.
# Метки job'а по умолчанию (self-hosted,Linux,X64) удовлетворяются ЛЮБЫМ self-hosted
# runner'ом, видимым репозиторию, — включая пул организации, если репозиторий в неё
# перенесли. Именно так деплой crm-udora уехал на корпоративный runner и завис на
# pull buildkit (spec 2026-09-08). Пиним метки по факту живого runner'а (не по
# константе bootstrap-runner.sh — она может разойтись с реальным парком и повесить
# деплой в queued навсегда). Вызывается из ensure_runner_online, где уже гарантирован
# jq и заполнены $labels_var/$runners/$required_json/$sel/$REPO (dynamic scoping
# bash — локальные переменные caller'а видны отсюда).
pin_runner_labels() {
  [[ -n "$labels_var" ]] && return 0        # задано руками — не трогаем
  local actual
  # Метки ОДНОГО runner'а — того самого, что реально возьмёт job (тот же $sel/$req,
  # которым caller уже отфильтровал online_count), а НЕ объединение меток ВСЕХ
  # online-runner'ов репозитория. Объединение при двух runner'ах с разными наборами
  # не совпадает НИ С ОДНИМ из них: следующий прогон не найдёт подходящего runner'а
  # по такому пину → лишний re-provision здорового runner'а → verify-таймаут →
  # деплой висит в queued навсегда (фикс-раунд 1, Important 2).
  #
  # Внешний P1-ревью (фикс-раунд 3): $sel фильтрует ТОЛЬКО по требуемым меткам
  # (по умолчанию self-hosted/Linux/X64) — им может удовлетворять и ЧУЖОЙ
  # runner, если admin организации зарегистрировал свой repo-level runner на
  # ЭТОМ репозитории (реальный кейс, отличный от гипотезы «org-раннеры видны
  # без регистрации на репо» — та не подтвердилась прозвоном 2026-09-08). `.[0]`
  # без доп. фильтра мог выбрать его — мы бы запинили ЧУЖИЕ метки, и
  # online_count в ensure_runner_online засчитал бы чужой пул за наш. Поэтому
  # среди подходящих runner'ов берём ТОЛЬКО несущего метку sandbox-prod (её
  # ставит infra/aspect-6/bootstrap/bootstrap-runner.sh КАЖДОМУ нашему
  # runner'у) — и пиним ФАКТИЧЕСКИЕ метки именно его, не константу. $prod_filter
  # (объявлен в ensure_runner_online, dynamic scoping) — ЕДИНСТВЕННЫЙ источник
  # литерала "sandbox-prod": сюда доходим только когда labels_var пуст (см.
  # return 0 выше), а значит $prod_filter гарантированно непуст (фикс-раунд 4,
  # "мелочь" — не дублировать литерал на двух поверхностях).
  #
  # БЕЗ select(.status=="online") (внешний P1-ревью, раунд 2, P1-2): GitHub
  # отдаёт метки runner'а в том же ответе независимо от статуса — caller из
  # zombie-ветки (наш runner зарегистрирован, но offline) хочет запинить их
  # ИМЕННО оттуда, до возврата. Для caller'ов с уже подтверждённым online
  # (оба online_count>0 сайта) `.[0]` эквивалентен прежнему поведению — под
  # normal-моделью песочницы зарегистрирован ровно один наш runner.
  actual=$(printf '%s' "$runners" | jq -c --argjson req "$required_json" \
    "[.runners[]? | $sel${prod_filter}] | if length==0 then [] else (.[0].labels | map(.name) | unique) end") || return 0
  if [[ -z "$actual" || "$actual" == "[]" ]]; then
    # Подходящие runner'ы есть (иначе сюда бы не позвали), но НИ ОДИН
    # не наш — запинить чужие метки хуже, чем не пинить вообще: тогда
    # следующий прогон гарантированно не найдёт своего runner'а по пину.
    echo "⚠️  Self-hosted runner(ы) с нужными метками есть, но ни один"
    echo "   не несёт метку sandbox-prod (наш опознавательный маркер) — не"
    echo "   пиню RUNNER_LABELS, это были бы чужие метки."
    return 0
  fi
  # POST (create), НЕ PATCH (update) — умышленно: если переменную уже задали
  # руками, POST вернёт 409 и НЕ перетрёт её значение. PATCH тут был бы опасен —
  # сервер молча заменил бы ручной override нашим авто-пином.
  if gh api -X POST "repos/${REPO}/actions/variables" \
       -f name=RUNNER_LABELS -f value="$actual" >/dev/null 2>&1; then
    echo "✓ RUNNER_LABELS=${actual} — деплой закреплён за runner'ом песочницы."
    return 0
  fi
  # Внешний P1-ревью (фикс-раунд 2, P1-1): POST мог провалиться по двум
  # неотличимым по коду ответа причинам — гонка (кто-то создал переменную
  # МЕЖДУ нашим GET наверху и этим POST, тогда 409) или реальный сбой прав/
  # scope токена (403). Перечитываем: подходящее значение (несёт наш маркер
  # sandbox-prod) — чужой писатель уже сделал работу за нас, продолжаем молча.
  local reread
  reread=$(gh api "repos/${REPO}/actions/variables/RUNNER_LABELS" -q .value 2>/dev/null) || reread=""
  if [[ -n "$reread" && "$reread" == *sandbox-prod* ]]; then
    return 0
  fi
  # Пина действительно нет — молчаливое предупреждение здесь означало бы, что
  # push всё равно пройдёт, а workflow до следующего прогона останется на трёх
  # дефолтных метках и может уехать на чужой self-hosted пул. Фатально —
  # только там, где это реально опасно: owner guard выше уже установил
  # $_owner_type ("Organization" — единственное значение, доживающее до этой
  # точки без exit, dynamic scoping), либо мы только что видели чужой online-
  # runner на этом же прогоне ($foreign_online, тот же приём). Личный репозиторий
  # без замеченного чужого runner'а — прежнее предупреждение, деплой идёт.
  if [[ "${_owner_type:-}" == "Organization" || "${foreign_online:-0}" -eq 1 ]]; then
    echo "❌ Не удалось закрепить RUNNER_LABELS, и повторное чтение подтверждает:"
    echo "   переменной нет. Без неё job может уйти на чужой self-hosted runner —"
    echo "   останавливаю ДО push."
    echo "   Проверь: у токена gh auth есть права на repo variables? Сверь"
    echo "   gh variable list — переменная могла остаться занятой вручную."
    return 1
  fi
  echo "⚠️  Не удалось записать RUNNER_LABELS в репозиторий."
  echo "   Деплой всё равно пойдёт по текущему online-runner'у."
  echo "   Сверь gh variable list — переменная уже могла быть создана"
  echo "   параллельно, либо у токена gh auth нет прав на repo variables."
}

ensure_runner_online() {
  # DEPLOY_API_URL: shell env → распарсенный .env → дефолт (Codex P2: пилот мог
  # задать staging-URL в .env, не экспортируя его в shell — иначе provision ушёл бы
  # на prod с .env-токеном). lookup_env() из _dotenv.sh: file-based, last-wins.
  local api="${DEPLOY_API_URL:-}"
  [[ -z "$api" ]] && api="$(lookup_env DEPLOY_API_URL .env)"
  [[ -z "$api" ]] && api="https://api.flowwow.co"
  local timeout="${RUNNER_VERIFY_TIMEOUT:-120}"
  local interval="${RUNNER_VERIFY_INTERVAL:-5}"

  # RUNNER_LABELS override (деплой переведён на github-hosted runner'ы): если var
  # задан и не содержит self-hosted — self-hosted провижининг нерелевантен, no-op.
  # ВАЖНО: на отсутствующей var (404, штатно для закрытой песочницы) `gh api … -q`
  # НЕ фильтрует error-ответ — печатает СЫРОЕ тело {"message":"Not Found",…} в stdout
  # и выходит ≠0; `2>/dev/null` глушит лишь stderr. Поэтому сбрасываем labels_var в ""
  # по коду выхода gh — иначе тело 404 (без 'self-hosted') принимается за «чужие метки»
  # → провижининг runner'а пропускается → деплой виснет в queued (онбординг-инцидент 2026-06).
  local labels_var
  labels_var=$(gh api "repos/${REPO}/actions/variables/RUNNER_LABELS" -q .value 2>/dev/null) || labels_var=""
  if [[ -n "$labels_var" && "$labels_var" != *self-hosted* ]]; then
    echo "→ RUNNER_LABELS=${labels_var} (не self-hosted) — провижининг runner'а пропущен."
    return 0
  fi

  # jq обязателен (есть в depends-check start.sh). Без него состояние runner'а
  # НЕ угадываем, а падаем явно — иначе counts=0 → здоровый runner трактуется как
  # orphan → лишний re-provision (Codex P2).
  if ! command -v jq >/dev/null 2>&1; then
    echo "❌ jq не установлен — он нужен для проверки состояния runner'а перед деплоем."
    echo "   Поставь jq (brew install jq / sudo apt install jq) и повтори. Secrets уже обновлены."
    return 1
  fi
  # Сбой запроса списка runner'ов (сеть / права) — НЕ трактуем как «runner'ов нет»
  # (иначе re-provision снёс бы здоровый runner через --replace). Падаем явно (Codex P2).
  local runners
  if ! runners=$(gh api "repos/${REPO}/actions/runners" 2>/dev/null); then
    echo "❌ Не удалось получить список runner'ов от GitHub (gh api .../actions/runners)."
    echo "   Проверь сеть и что gh авторизован с доступом к репо, потом повтори."
    echo "   GitHub Secrets уже обновлены, повтор идемпотентен."
    return 1
  fi
  [[ -z "$runners" ]] && runners='{"runners":[]}'

  # Требуемые метки = vars.RUNNER_LABELS (если задан) иначе дефолт deploy.yml. Runner
  # засчитывается, только если несёт ВСЕ требуемые метки — иначе job его не возьмёт и
  # деплой повиснет (Codex P2: кастомный self-hosted набор вроде +gpu не должен ложно
  # проходить по одним дефолтным меткам).
  local required_json="${labels_var:-}"
  [[ -z "$required_json" ]] && required_json='["self-hosted","Linux","X64"]'
  local sel='select([.labels[]?.name] as $h | ($req | all(. as $r | ($h | index($r)) != null)))'
  # Внешний P1-ревью (фикс-раунд 3): под дефолтными метками (self-hosted/Linux/
  # X64, labels_var не задан) в $sel проходит ЛЮБОЙ self-hosted runner, включая
  # чужой, зарегистрированный admin'ом организации НА ЭТОМ репозитории — и
  # online_count>0 засчитал бы его пул за здоровый, ровно исходный инцидент
  # crm-udora. При ручном override (labels_var задан) второй раз не
  # угадываем — админ явно объявил свой критерий, sandbox-prod не форсируем
  # (кастомный self-hosted набор вроде +gpu может законно не нести эту метку).
  local prod_filter=""
  [[ -z "$labels_var" ]] && prod_filter=' | select(any(.labels[]?; .name=="sandbox-prod"))'
  local online_count total_count
  online_count=$(printf '%s' "$runners" | jq --argjson req "$required_json" "[.runners[]? | select(.status==\"online\") | $sel${prod_filter}] | length")
  # $prod_filter и здесь (фикс-раунд 4): без него ЧУЖОЙ offline-runner (тех же
  # base-меток, без sandbox-prod) засчитывался бы в total_count и уводил бы в
  # zombie-ветку ниже («watchdog поднимет за ~5 мин») — а поднимать нечего,
  # это не наш runner, деплой висел бы в queued навсегда под враньём про зомби.
  total_count=$(printf '%s' "$runners" | jq --argjson req "$required_json" "[.runners[]? | $sel${prod_filter}] | length")

  if [[ "$online_count" -gt 0 ]]; then
    echo "✓ runner online — деплой подхватится."
    # Внешний P1-ревью (фикс-раунд 2, P1-1): отказ пина здесь может быть
    # фатальным (org-репо / уже виденный чужой runner) — не проглатываем код
    # возврата, иначе push продолжился бы вслепую поверх дефолтных меток.
    pin_runner_labels || return 1
    return 0
  fi
  # online_count (с $prod_filter в авто-режиме) мог остаться 0, хотя runner с
  # нужными БАЗОВЫМИ метками online ЕСТЬ — просто чужой. Отличаем это от
  # «online-runner'ов вообще нет», чтобы не засчитать чужой пул за здоровый
  # (zombie-ветка ниже) и не соврать в сообщении о провижининге.
  local foreign_online=0
  if [[ -z "$labels_var" ]]; then
    local raw_online_count
    raw_online_count=$(printf '%s' "$runners" | jq --argjson req "$required_json" "[.runners[]? | select(.status==\"online\") | $sel] | length")
    if [[ "$raw_online_count" -gt 0 ]]; then
      echo "⚠️  На репозитории есть online self-hosted runner с нужными метками,"
      echo "    но без метки sandbox-prod — это не runner песочницы, похоже на"
      echo "    чужой runner-пул (например, организации). Провижиню свой runner..."
      foreign_online=1
    fi
  fi
  if [[ "$total_count" -gt 0 && "$foreign_online" -eq 0 ]]; then
    echo "⚠️  runner зарегистрирован, но offline — вероятно зомби; server-side"
    echo "    watchdog поднимет его за ~5 мин, деплой подождёт в queued."
    echo "    Если завис надолго — см. troubleshooting.md «деплой висит в queued»."
    # Внешний P1-ревью (фикс-раунд 2, P1-2): GitHub отдаёт метки offline-
    # runner'а в том же ответе, что и для online — пиним их ИЗ НАЙДЕННОЙ
    # регистрации до возврата, не дожидаясь пока watchdog поднимет runner.
    # Политику «зомби своего runner'а не перепровижиниваем» это не меняет —
    # только фиксирует метки, чтобы workflow не остался на трёх дефолтных
    # (без sandbox-prod) на всё окно ожидания watchdog'а.
    pin_runner_labels || return 1
    return 0
  fi

  # Runner(ы) зарегистрированы, но НИ ОДИН не несёт требуемых меток — типичный
  # симптом дрейфа vars.RUNNER_LABELS (метку переименовали / проект переехал на
  # другую машину / устарел наш же авто-пин из pin_runner_labels — отличить
  # «задано руками» от «запинили мы» скрипт не может). НО есть и легитимный
  # случай с тем же симптомом: репозиторий перенесли в организацию, на нём
  # остался ЧУЖОЙ repo-level runner организации, своего ещё нет — пин валиден,
  # фильтр просто пока никого не пропускает, а провижининг ниже как раз чинит.
  # Поэтому провижининг ниже всё равно попробуем (не early-return), но
  # называем переменную СРАЗУ, а не молча после verify-таймаута — иначе ни
  # пилот, ни его агент не догадаются её проверить, и явно хеджируем: удалять
  # `RUNNER_LABELS` — откат защиты (без пина деплой снова может угнать чужой
  # runner-пул, ради чего пин и делался), поэтому только если провижининг НЕ
  # починит (фикс-раунд 1/2, Important 3).
  if [[ -n "$labels_var" ]]; then
    local any_registered
    any_registered=$(printf '%s' "$runners" | jq '[.runners[]?] | length')
    if [[ "$any_registered" -gt 0 ]]; then
      echo "⚠️  Runner(ы) зарегистрированы, но ни один не несёт всех меток из"
      echo "    vars.RUNNER_LABELS=${labels_var}. Если провижининг ниже поднимет"
      echo "    нужный runner — это и есть починка, удалять переменную не надо."
      echo "    Если НЕ поднимет и метки парка изменились — сверь gh variable list,"
      echo "    и если пин устарел — gh variable delete RUNNER_LABELS (скрипт"
      echo "    перепиньит сам)."
    fi
  fi

  # Не «не зарегистрирован» — это неверно в кейсе выше (runner'ы ЕСТЬ, просто
  # не подошли по меткам) и противоречило бы предупреждению прямо над этой
  # строкой. Формулировка верна в обоих случаях: и настоящий orphan, и
  # runner с чужими метками одинаково «нет online runner'а с нужными». При
  # foreign_online=1 (чужой runner online) этот текст был бы противоречием
  # ещё раз — «Провижиню свой runner...» выше уже это сказал, не дублируем.
  if [[ "$foreign_online" -eq 0 ]]; then
    echo "→ Нет online self-hosted runner'а с нужными метками — провижиню..."
  fi
  # deploy_token берём из .env через lookup_env (_dotenv.sh: read_env_value срезает
  # inline-комментарии/кавычки) — не дублируем ad-hoc парсинг, иначе `TOKEN=abc # note`
  # ушёл бы Bearer'ом «abc # note» (Codex P2).
  local deploy_token="${SANDBOX_DEPLOY_TOKEN:-}"
  [[ -z "$deploy_token" ]] && deploy_token="$(lookup_env SANDBOX_DEPLOY_TOKEN .env)"
  if [[ -z "$deploy_token" ]]; then
    echo "❌ SANDBOX_DEPLOY_TOKEN не задан в .env — он нужен, чтобы запросить runner."
    echo "   Впиши его в .env и повтори ./infra/sync-secrets.sh."
    echo "   GitHub Secrets уже обновлены, повтор идемпотентен."
    return 1
  fi

  local reg
  reg=$(gh api -X POST "repos/${REPO}/actions/runners/registration-token" -q .token 2>/dev/null || echo "")
  # `gh -q .token` на 2xx-ответе без поля token отдаёт литерал "null" — отсеиваем
  # его наравне с пустой строкой, чтобы не отправить registration_token:"null".
  if [[ -z "$reg" || "$reg" == "null" ]]; then
    echo "❌ Не удалось получить registration-token от GitHub."
    echo "   gh должен иметь admin-права на репо: gh auth login (с admin), потом повтори."
    return 1
  fi

  if ! curl -fsS -X POST "${api}/runner/provision" \
      -H "Authorization: Bearer ${deploy_token}" \
      -H "Content-Type: application/json" \
      -d "{\"repo\":\"${REPO}\",\"registration_token\":\"${reg}\"}" >/dev/null; then
    echo "❌ Deploy API отклонил запрос на провижининг runner'а."
    echo "   Проверь SANDBOX_DEPLOY_TOKEN; если повторяется — обратись к Flowwow."
    return 1
  fi
  echo "→ Запрос отправлен, жду пока runner появится online (до ${timeout}с)..."

  local waited=0
  while [[ "$waited" -lt "$timeout" ]]; do
    sleep "$interval"
    waited=$((waited + interval))
    runners=$(gh api "repos/${REPO}/actions/runners" 2>/dev/null || echo '{"runners":[]}')
    [[ -z "$runners" ]] && runners='{"runners":[]}'
    # Тот же $prod_filter, что и в первой проверке выше — иначе уже
    # присутствовавший ЧУЖОЙ online-runner засчитался бы за завершённый
    # провижининг НАШЕГО на первой же итерации, ничего не дождавшись.
    online_count=$(printf '%s' "$runners" | jq --argjson req "$required_json" "[.runners[]? | select(.status==\"online\") | $sel${prod_filter}] | length")
    if [[ "$online_count" -gt 0 ]]; then
      echo "✓ runner online — провижининг завершён (${waited}с)."
      pin_runner_labels || return 1
      return 0
    fi
  done
  echo "❌ Runner не появился online за ${timeout}с. Запрос принят, но регистрация"
  echo "   не завершилась (server-side). Проверь SANDBOX_DEPLOY_TOKEN; если"
  echo "   повторяется — обратись к Flowwow (это не проблема твоего кода)."
  return 1
}

echo ""
echo "→ Проверяю self-hosted runner перед деплоем..."
if ! ensure_runner_online; then
  exit 1
fi

# --- Commit + push -----------------------------------------------------------
# Stage manifest. Stage .env.example deletion ONLY if это действительно `D`.
# Modification уже rejected dirty-check'ом выше.

git add runtime-secrets.txt
env_example_state=$(git status --porcelain -- .env.example 2>/dev/null | head -1)
env_example_finalized=0
if [[ "$env_example_state" =~ ^(D[\ D]|[\ D]D) ]]; then
  git add -A -- .env.example || true
  env_example_finalized=1
fi

manifest_changed=0
if ! git diff --cached --quiet -- runtime-secrets.txt 2>/dev/null; then
  manifest_changed=1
fi

if [[ "$env_example_finalized" -eq 1 && "$manifest_changed" -eq 1 ]]; then
  subject="chore: rotate runtime secrets + finalize onboarding (manifest updated)"
elif [[ "$env_example_finalized" -eq 1 ]]; then
  subject="chore: rotate runtime secrets + finalize onboarding"
elif [[ "$manifest_changed" -eq 1 ]]; then
  subject="chore: rotate runtime secrets (manifest updated)"
else
  subject="chore: rotate runtime secrets"
fi

if git diff --cached --quiet; then
  git commit --allow-empty -m "$subject" >/dev/null
else
  git commit -m "$subject" >/dev/null
fi

echo ""
echo "→ Запускаю деплой через push в main..."
if git push origin main 2>&1; then
  echo ""
  echo "✓ Готово. Деплой запущен."
  echo "  Через ~1-2 минуты твои новые ключи будут работать в проде."
  echo "  Следить за прогрессом: вкладка Actions на GitHub."
else
  echo ""
  echo "✗ Не получилось запустить деплой (нет прав / branch protection / network)."
  git reset --keep origin/main >/dev/null 2>&1
  echo "  Откатил локальный rotation-commit, чтобы можно было повторить."
  echo "  GitHub Secrets уже обновлены — повторный sync только перезапишет."
  echo "  Попроси агента: «обнови ключи в проде» — он разрулит."
  exit 1
fi
