#!/usr/bin/env bash
set -euo pipefail

# vibecoder start.sh — одноразовая инициализация после клонирования.
# Проверяет окружение, готовит .env, ставит pre-commit hook.
# Idempotent — можно запускать многократно.

# --- Human-friendly error helper ---
# Печатает сообщение об ошибке + inline action (что конкретно сделать),
# а в конце универсальный escalation-tail.
human_err() {
  local msg="$1"
  local action="$2"
  echo ""
  echo "❌ $msg"
  echo "$action"
  echo ""
  echo "Если что-то идёт не так — открой Claude Code или Codex"
  echo "и попроси агента разобраться, либо https://sandbox.flowwow.co/learn"
  echo ""
  exit 1
}

# --- OS check ---
case "${OSTYPE:-$(uname -s)}" in
  darwin*|Darwin*)
    OS=macOS
    ;;
  linux-gnu*|Linux*)
    OS=Linux
    ;;
  msys*|cygwin*|win32*|MINGW*)
    human_err "Похоже, скрипт запущен в нативном Windows (Git Bash / PowerShell)." \
      "   На Windows пилот работает внутри WSL2 (Ubuntu) — там окружение = Linux и скрипт работает.
   Установи WSL2 (PowerShell от администратора → wsl --install → перезагрузка), открой Ubuntu
   и запусти ./infra/start.sh оттуда. Подробнее — docs/runbooks/troubleshooting.md (раздел про Windows)."
    ;;
  *)
    human_err "Неизвестная ОС: ${OSTYPE:-$(uname -s)}." "   На пилоте поддержаны macOS и Linux (best-effort)."
    ;;
esac

# --- parse flags ---
REMAINING_ARGS=()
for arg in "$@"; do
  case "$arg" in
    --check-os-only|--check-deps-only|--check-auth-only|--env-only|--hook-only|--check-slug-only|--access-only)
      REMAINING_ARGS+=("$arg")
      ;;
    --*)
      echo "❌ Неизвестный флаг: $arg"
      echo "   Допустимые флаги (для отладки/тестов): --check-os-only, --check-deps-only, --check-auth-only, --env-only, --hook-only, --check-slug-only, --access-only"
      echo "   Без флагов — полная инициализация."
      exit 2
      ;;
    *)
      # позиционные аргументы пропускаем (игнорируются скриптом)
      ;;
  esac
done
set -- "${REMAINING_ARGS[@]+"${REMAINING_ARGS[@]}"}"

# --- early exit для тестов ---
if [[ "${1:-}" == "--check-os-only" ]]; then
  exit 0
fi

# --- helpers: setup_env / setup_hook ---
# Эти функции вынесены, чтобы --env-only и --hook-only могли работать
# БЕЗ предварительной проверки gh auth (отладка step-by-step).
setup_env() {
  if [[ -f .env ]]; then
    # Audit: ужесточаем права если .env остался с слабыми perms.
    local current_mode
    current_mode=$(stat -c %a .env 2>/dev/null || stat -f %A .env 2>/dev/null || echo "")
    if [[ "$current_mode" != "600" ]]; then
      chmod 600 .env
      echo "✓ .env уже существует — права ужесточены до 600 (было $current_mode)"
    else
      echo "✓ .env уже существует — оставляю как есть"
    fi
    return 0
  fi

  if [[ ! -f .env.example ]]; then
    echo "⚠️  .env не найден и .env.example тоже — пропускаю шаг (необычное состояние template'а)"
    return 0
  fi

  echo ""
  echo "🔑 .env не найден — это твой файл секретов, его нужно создать вручную."
  echo ""
  echo "   В репо есть .env.example — переименуй его в .env. Это будет ТВОЙ"
  echo "   файл секретов: сюда же ты будешь складывать ключи API в будущем."
  echo ""
  echo "   Как переименовать:"
  echo "     • В VS Code / редакторе IDE: правый клик на .env.example → Rename → .env"
  echo "     • В Finder: файлы, начинающиеся с точки, по умолчанию скрыты —"
  echo "       сначала нажми Cmd+Shift+. (точка), чтобы показать их, потом"
  echo "       правый клик на .env.example → Переименовать → .env"
  echo "     • В терминале: mv .env.example .env"
  echo ""
  echo "   После переименования открой .env и впиши:"
  echo "     • SANDBOX_DEPLOY_TOKEN — из твоего парольного менеджера"
  echo "       (токен показывается один раз на admin /welcome странице"
  echo "        и НЕ пересылается в email; если потерял — на admin /me"
  echo "        есть кнопка «Выпустить токен заново»)"
  echo "     • SANDBOX_SLUG — slug твоего проекта (имя GitHub-репо)"
  echo ""
  echo "   Потом запусти ./infra/start.sh снова."
  echo ""
  exit 1
}

# Устанавливает pre-commit hook с проверкой gitleaks.
# Тело hook'а: set -euo pipefail + проверка существования gitleaks (exit 127 vs.
# реальная находка секрета — раньше hook путал эти случаи).
setup_hook() {
  local hooks_dir
  if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
    echo "⚠️  .git не найден — пропускаю установку pre-commit hook"
    return 0
  fi
  # git rev-parse --git-path hooks, а НЕ наивная склейка "$repo_root/.git/hooks":
  # в git-worktree `.git` — ФАЙЛ (gitdir: <путь к .git/worktrees/<name>>), не
  # каталог, и склейка даёт "…/.git/hooks/pre-commit: Not a directory" под
  # set -euo pipefail — сырую ошибку bash вместо штатного сообщения. Каждый
  # свежий feature-worktree пилота (AGENTS.md, инвариант №6) — именно этот
  # случай. --git-path резолвит РЕАЛЬНЫЙ (общий для всех worktree одного репо)
  # каталог hooks корректно в обоих случаях.
  hooks_dir="$(git rev-parse --git-path hooks 2>/dev/null)" || hooks_dir=""
  if [[ -z "$hooks_dir" || ! -d "$hooks_dir" ]]; then
    echo "⚠️  Не нашёл каталог git hooks — пропускаю установку pre-commit hook"
    return 0
  fi
  local hook_path="$hooks_dir/pre-commit"
  if [[ -f "$hook_path" ]]; then
    echo "✓ pre-commit hook уже существует — оставляю как есть"
    return 0
  fi
  cat > "$hook_path" <<'HOOK_EOF'
#!/usr/bin/env bash
set -euo pipefail

if ! command -v gitleaks >/dev/null 2>&1; then
  echo "❌ gitleaks не установлен — pre-commit hook не может проверить секреты."
  echo "   Установи: brew install gitleaks (или эквивалент для твоей ОС)."
  echo "   Без gitleaks commit не разрешён — обход через --no-verify запрещён safety rules."
  exit 1
fi

gitleaks protect --staged --redact || {
  echo "❌ gitleaks обнаружил потенциальный секрет в staged изменениях."
  echo "   Если это false positive — добавь в .gitleaks.toml allowlist."
  echo "   НЕ обходи через --no-verify."
  exit 1
}
HOOK_EOF
  chmod +x "$hook_path"
  echo "✓ Установлен pre-commit hook (gitleaks)"
}

# Проверяет, что имя GitHub-репо совпадает с SANDBOX_SLUG из .env.
# Если SANDBOX_SLUG не задан или gh repo view не отвечает — печатает warning и
# возвращает 0 (не блокер первого запуска start.sh до создания репо).
# Если задан и не совпадает — печатает инструкцию и возвращает non-zero.
check_slug() {
  local expected_slug=""
  if [[ -f .env ]]; then
    expected_slug=$(grep -E '^SANDBOX_SLUG=' .env | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'" || true)
  fi

  if [[ -z "$expected_slug" ]]; then
    echo "⚠️  SANDBOX_SLUG не задан в .env — пропускаю проверку repo name = slug."
    echo "   Допиши SANDBOX_SLUG=<slug со страницы admin /welcome> в .env при следующем запуске."
    return 0
  fi

  # Имя репо читаем через gh_repo_field, а не голым `gh repo view -q`: на HTTP-ошибке
  # фильтр НЕ применяется и в stdout уезжает СЫРОЕ тело ответа. Непустой ответ ещё не
  # значит «это имя репо» — без проверки формы пилоту предлагалось переименовать
  # репозиторий в JSON (`gh repo rename {"message":"Requires authentication",…}`).
  local actual_repo_name rc=0
  actual_repo_name=$(gh_repo_field name .name is_repo_name) || rc=$?

  if [[ "$rc" -eq 3 ]]; then
    echo "⚠️  Не удалось получить имя репо через gh repo view (репо ещё не создан?)."
    echo "   Проверка repo name = slug пропущена — запусти ./infra/start.sh снова после первого push'а."
    return 0
  fi

  if [[ "$rc" -ne 0 ]]; then
    echo "⚠️  GitHub ответил на запрос имени репо неожиданно — проверка repo name = slug пропущена."
    echo "   Обычно это транзиентный сбой gh (и это уже после 3 попыток с backoff):"
    echo "   запусти ./infra/start.sh ещё раз, скрипт идемпотентен."
    echo "   Если повторяется — проверь gh auth status."
    return 0
  fi

  if [[ "$actual_repo_name" != "$expected_slug" ]]; then
    echo ""
    echo "❌ Имя репо не совпадает со slug."
    echo "   Текущее имя: $actual_repo_name"
    echo "   Ожидается:   $expected_slug"
    echo "   Переименуй репо: gh repo rename $expected_slug"
    echo "   (или поправь SANDBOX_SLUG в .env если slug изменился)"
    echo ""
    return 1
  fi

  echo "✓ Имя репо = slug ($expected_slug)"
  return 0
}

# --- gh: логин запустившего -------------------------------------------------
# ВАЖНО, почему проверяется ФОРМА ответа, а не только код возврата: `gh api …
# --jq` (как и `gh repo view … -q`) на HTTP-ошибке НЕ применяет фильтр — он
# копирует СЫРОЕ тело ответа в STDOUT и выходит ≠0, а `2>/dev/null` глушит лишь
# stderr. На протухшем/транзиентно отбитом токене вызывающий получает
# {"message":"Requires authentication",…}, а НЕ пустую строку: проверка «не
# определилось» через -z на таком ответе слепа. Ровно эта грабля описана в
# sync-secrets.sh про RUNNER_LABELS (онбординг-инцидент 2026-06).
#
# Форма GitHub-логина: буквы/цифры/дефис, дефис не первым и не последним.
is_gh_login() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]
}

# Форма имени GitHub-репо: буквы/цифры/точка/дефис/подчёркивание. Тело
# HTTP-ошибки (фигурные скобки, кавычки, двоеточия, пробелы) под неё не подходит.
is_repo_name() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]
}

# Печатает логин запустившего в stdout; при неудаче — ничего и return 1.
# Ретрай 3× с backoff — как у invite ниже: транзиентный 401 «Requires
# authentication» на череде вызовов gh это secondary rate-limit, не потеря прав.
gh_login() {
  local out attempt
  for attempt in 1 2 3; do
    if out="$(gh api user --jq .login 2>/dev/null)" && is_gh_login "$out"; then
      printf '%s' "$out"
      return 0
    fi
    [[ "$attempt" -lt 3 ]] && sleep "$attempt"
  done
  return 1
}

# Читает одно поле текущего репо через `gh repo view`, печатает значение в stdout.
# $1 — поле для --json, $2 — jq-путь для -q, $3 — функция-валидатор формы.
#
# Коды возврата разводят ТРИ исхода, и первые два путать нельзя:
#   0 — значение получено и прошло проверку формы;
#   3 — спрашивать было нечего: stdout пуст. Так gh ведёт себя, когда в папке нет
#       git-remote'а, т.е. репозитория на GitHub ещё нет — штатное состояние до
#       первого push'а, ретрай тут ничего не изменит;
#   1 — запрос был, но ответ не то, что мы просили: в stdout тело HTTP-ошибки
#       (см. is_gh_login). Это СБОЙ. Приравнять его к «репозитория ещё нет»
#       значило бы молча пропустить выдачу доступов и дойти до «Инициализация
#       завершена» — у пилота остался бы репозиторий, который flowwow-sandbox не
#       читает, и неработающий деплой без единого сообщения об ошибке.
# Ретрай 3× с backoff — как у gh_login и invite: транзиентный 401 на череде
# вызовов gh это secondary rate-limit, а не потеря прав.
gh_repo_field() {
  local field="$1" jq_path="$2" check="$3" out rc attempt
  for attempt in 1 2 3; do
    rc=0
    out="$(gh repo view --json "$field" -q "$jq_path" 2>/dev/null)" || rc=$?
    if [[ "$rc" -eq 0 ]] && "$check" "$out"; then
      printf '%s' "$out"
      return 0
    fi
    [[ -z "$out" ]] && return 3
    [[ "$attempt" -lt 3 ]] && sleep "$attempt"
  done
  return 1
}

# Сбой lookup'а репо — общий текст для владельца и slug'а. Отдельно от «репозитория
# ещё нет»: там мы штатно пропускаем выдачу, здесь — останавливаемся.
lookup_failed() {
  echo "❌ Не понял, что за репозиторий в этой папке — GitHub ответил неожиданно." >&2
  echo "   Обычно это транзиентный сбой gh (и это уже после 3 попыток с backoff):" >&2
  echo "   запусти ./infra/start.sh ещё раз, скрипт идемпотентен." >&2
  echo "   Если повторяется — проверь gh auth status." >&2
  echo "   Доступ flowwow-sandbox к репо НЕ выдан, и без него деплой не заработает," >&2
  echo "   поэтому останавливаюсь: «инициализация завершена» здесь была бы неправдой." >&2
}

# Владелец-организация: логин организации не совпадёт ни с одним человеческим, и
# наивное сравнение логинов отказывало бы ВСЕМ, включая admin'а проекта (spec
# 2026-09-08, org-owned pilot repos — та же логика, что в sync-secrets.sh, Task 4).
# Право на операцию доказывается admin-правами на репозиторий: ОБА поля читаем
# ОДНИМ запросом с составным --jq (а не двумя отдельными) и ретраим 3× с backoff —
# ровно как gh_login/gh_repo_field/инвайт выше в этом же файле. Этот вызов идёт
# третьим-четвёртым подряд к gh, и транзиентный 401 / secondary rate-limit на
# череде вызовов — известная в этом репо грабля, не гипотетическая.
#
# Форма проверяется по ОБОИМ полям (owner.type ∈ {Organization,User},
# permissions.admin ∈ {true,false}), а не фактом наличия TAB в ответе:
# частично разобранный 200 (например, без .permissions — jq отдаёт `null` на
# отсутствующем поле) даёт TAB и НЕ похож на HTTP-ошибку, но это не тот TSV,
# которого мы ждём — предикаты скопированы из sync-secrets.sh (Task 4), чтобы
# такой ввод падал в ретрай, а не объявлялся определившимся «не твой».
is_owner_type() { [[ "$1" == "Organization" || "$1" == "User" ]]; }
is_bool_str() { [[ "$1" == "true" || "$1" == "false" ]]; }

# Печатает "owner_type\tis_admin" в stdout при успехе; при неудаче после 3 попыток
# (тело HTTP-ошибки вместо ожидаемых полей — `--jq` на error-ответе НЕ применяет
# фильтр и копирует тело в stdout — форму не пройдёт ни одно из двух полей) —
# ничего, return 1. Общая для org_admin_state и check_org_admin ниже.
org_admin_probe() {
  local owner="$1" slug="$2" out owner_type is_admin attempt
  for attempt in 1 2 3; do
    out="$(gh api "repos/${owner}/${slug}" --jq '[.owner.type, (.permissions.admin|tostring)] | @tsv' 2>/dev/null)" || out=""
    owner_type="${out%%$'\t'*}"
    is_admin="${out#*$'\t'}"
    if is_owner_type "$owner_type" && is_bool_str "$is_admin"; then
      printf '%s\t%s' "$owner_type" "$is_admin"
      return 0
    fi
    [[ "$attempt" -lt 3 ]] && sleep "$attempt"
  done
  return 1
}

# Тихий (без сообщений пилоту) тройной исход: 0 — организация + у ME admin;
# 1 — определённо нет (оба поля получены, но это не Organization+true); 2 — не
# определилось (пробник не смог получить оба поля после ретраев). Разводить 1 и 2
# обязательно: RC=1 — это «репозиторий не твой» (AGENTS.md/troubleshooting.md
# велят агенту на этой фразе закрыть кейс и не повторять запуск), а RC=2 — это
# транзиентный сбой, где закрывать кейс НЕЛЬЗЯ — иначе агент запирает владельца
# организации в тупике на ровном месте.
#
# Используется ОБОИМИ местами, которые трактуют владение: раннему гварду-
# подсказке ниже RC=2 и RC=0 одинаково говорят «молчи и иди обычным путём» (тот
# же fail-open, каким уже живёт остальная подсказка); check_org_admin ниже для
# setup_access добавляет к RC=2 явное сообщение вместо молчания.
org_admin_state() {
  local out
  out="$(org_admin_probe "$1" "$2")" || return 2
  [[ "${out%%$'\t'*}" == "Organization" && "${out#*$'\t'}" == "true" ]]
}

# Для setup_access: org_admin_state с явным сообщением на исход «не удалось
# определить» (RC=2) — ОТДЕЛЬНО от «репозиторий не твой» (RC=1), см. комментарий
# над org_admin_state. Возвращает тот же тройной код 0/1/2.
check_org_admin() {
  local rc=0
  org_admin_state "$1" "$2" || rc=$?
  if [[ "$rc" -eq 2 ]]; then
    echo "❌ Не понял, кому принадлежит репозиторий и есть ли у тебя admin — GitHub ответил неожиданно." >&2
    echo "   Обычно это транзиентный сбой gh (и это уже после 3 попыток с backoff):" >&2
    echo "   запусти ./infra/start.sh ещё раз, скрипт идемпотентен." >&2
    echo "   Если повторяется — проверь gh auth status." >&2
    echo "   Доступ flowwow-sandbox ещё НЕ выдан." >&2
  fi
  return "$rc"
}

# Уже ли flowwow-sandbox коллаборатор на репо: печатает 204 (да) или 404 (нет).
# Код берём из строки статуса `gh api -i` — она в stdout и на успехе, и на
# ошибке (прозвон gh 2.100.0), — а не из кода возврата: gh выходит ≠0 и на 404,
# и на транзиентном 401, а путать их здесь нельзя (см. #2 ниже). Разбор —
# раскрытием строки, без пайпа: под pipefail head/awk на SIGPIPE уронили бы
# присваивание. Ретрай 3× с backoff — как у gh_login/gh_repo_field.
collaborator_status() {
  local out first code attempt
  for attempt in 1 2 3; do
    out="$(gh api "repos/$1/$2/collaborators/flowwow-sandbox" -i 2>/dev/null)" || true
    first="${out%%$'\n'*}"
    code="${first#* }"
    code="${code%% *}"
    code="${code%$'\r'}"
    if [[ "$code" == "204" || "$code" == "404" ]]; then
      printf '%s' "$code"
      return 0
    fi
    [[ "$attempt" -lt 3 ]] && sleep "$attempt"
  done
  return 1
}

# Шаг #2: пригласить flowwow-sandbox коллаборатором на репо пилотника.
# (Провижининг runner'а — #3 — переехал в sync-secrets.sh: там deploy-токен уже
#  в .env и тот же push триггерит деплой, к которому runner обязан быть online.)
#
# Коды возврата: 0 — ок; 2 — отказ уже объяснён пилоту (вызывающий не должен
# добавлять свою догадку про admin-права); 1 — прочая неудача.
setup_access() {
  # Владельца и slug берём из окружения (отладка/тесты) либо спрашиваем у GitHub.
  # Тело ошибки gh (см. is_gh_login) — это не владелец и не имя репо. Раньше оно
  # приводилось к «не определён», а «не определён» уходило в ветку «репозитория ещё
  # нет» → пропуск выдачи доступов и exit 0: транзиентный 401 выдавался за штатный
  # первый запуск (Codex review PR #222, P1). Теперь исходы разведены по коду
  # возврата gh_repo_field: 3 — репозитория ещё нет, 1 — сбой, отказ.
  local owner="" slug="" rc=0
  if [[ -n "${SANDBOX_OWNER:-}" ]]; then
    owner="${SANDBOX_OWNER}"
    is_gh_login "$owner" || owner=""
  else
    owner="$(gh_repo_field owner .owner.login is_gh_login)" || rc=$?
    if [[ "$rc" -eq 1 ]]; then
      lookup_failed
      return 2
    fi
  fi
  rc=0
  if [[ -n "${SANDBOX_SLUG:-}" ]]; then
    slug="${SANDBOX_SLUG}"
    is_repo_name "$slug" || slug=""
  else
    slug="$(gh_repo_field name .name is_repo_name)" || rc=$?
    if [[ "$rc" -eq 1 ]]; then
      lookup_failed
      return 2
    fi
  fi
  if [[ -z "$owner" || -z "$slug" ]]; then
    echo "⚠️  SANDBOX_OWNER/SANDBOX_SLUG не определены — пропускаю выдачу доступов."
    return 0
  fi

  # --- owner guard ---
  # Выдача доступов — операция владельца репозитория. Проверка живёт ЗДЕСЬ, а не
  # в основном пути онбординга: ранний выход --access-only вызывает эту функцию
  # напрямую, и гвард снаружи он бы обошёл. Соавтор откроет проект в агенте,
  # агент прочитает AGENTS.md и добросовестно предложит «запустить онбординг» —
  # полагаться на текст инструкции тут нельзя.
  #
  # tr, а не ${me,,}: на macOS /bin/bash — 3.2, где такой раскрыв даёт
  # «bad substitution»; рядом в sync-secrets.sh уже есть bash-3.2-обходы.
  local me me_lc owner_lc is_org=0
  me="$(gh_login || true)"
  if [[ -z "$me" ]]; then
    echo "❌ Не понял, под каким GitHub-аккаунтом ты работаешь (gh api user)." >&2
    echo "   Проверь: gh auth status — там видно, залогинен ли ты." >&2
    echo "   Если нет — сделай gh auth login и запусти ./infra/start.sh снова." >&2
    return 2
  fi
  me_lc="$(printf '%s' "$me" | tr '[:upper:]' '[:lower:]')"
  owner_lc="$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')"
  if [[ "$me_lc" != "$owner_lc" ]]; then
    local org_rc=0
    check_org_admin "$owner" "$slug" || org_rc=$?
    if [[ "$org_rc" -eq 2 ]]; then
      # check_org_admin уже объяснил (STDERR): «не удалось определить» — НЕ то
      # же самое, что «репозиторий не твой» (см. комментарий над check_org_admin).
      return 2
    elif [[ "$org_rc" -eq 0 ]]; then
      is_org=1
      echo "→ Репозиторием владеет организация ${owner}, у тебя admin — продолжаю."
    else
      echo "❌ Доступы к проекту выдаёт владелец репозитория — а этот репозиторий не твой." >&2
      echo "   Репозиторий принадлежит ${owner}, ты — ${me}." >&2
      echo "   Похоже, ты соавтор проекта: владелец уже прошёл онбординг, тебе он не нужен." >&2
      echo "   Что делать соавтору — на странице проекта в Песочнице:" >&2
      echo "   https://sandbox.flowwow.co/me" >&2
      return 2
    fi
  fi

  # #2 — пригласить flowwow-sandbox коллаборатором (package-доступ наследуется от
  # репо). На ЛИЧНОМ репо — без `permission`, т.е. с write: read коллаборатору
  # личного репо GitHub больше не выдаёт (422 «Cannot assign flowwow-sandbox
  # permission of read», с 2026-09-22), так что другого уровня там нет. На репо
  # организации read по-прежнему выдаётся — там остаётся permission=pull.
  #
  # Личный репо, уже коллаборатор — не трогаем: PUT без permission на
  # существующем коллабораторе поднял бы выданный раньше read до write, а
  # повторный запуск на подключённом репо штатен (смена ноутбука — recovery.md).
  # Поэтому и на неопределённом ответе останавливаемся, а не PUT'им вслепую.
  # Организации проверка не нужна: PUT с permission=pull там идемпотентен и
  # вдобавок понижает до read write, приехавший вместе с репо из личного
  # аккаунта при переносе (Codex review PR #364).
  if [[ "$is_org" -eq 0 ]]; then
    local state=""
    if ! state="$(collaborator_status "$owner" "$slug")"; then
      echo "❌ #2 не понял, есть ли уже flowwow-sandbox на ${owner}/${slug} — GitHub ответил неожиданно." >&2
      echo "   Обычно это транзиентный сбой gh (и это уже после 3 попыток с backoff):" >&2
      echo "   запусти ./infra/start.sh ещё раз (скрипт идемпотентен)." >&2
      return 2
    fi
    if [[ "$state" == "204" ]]; then
      echo "✓ #2 flowwow-sandbox уже есть на ${owner}/${slug}"
      return 0
    fi
  fi

  # Явная проверка статуса: `cmd && echo` под set -e НЕ прерывает скрипт на
  # неудаче cmd (это non-final элемент &&-списка) → invite-фейл проглатывался.
  # gh временами отдаёт транзиентный HTTP 401 «Requires authentication» на первом
  # из череды вызовов (secondary rate-limit, не реальная потеря прав) — ретраим
  # invite до 3 раз с backoff. PUT collaborators идемпотентен, повтор безопасен.
  local perm_arg="" level="write" invited=0 attempt
  if [[ "$is_org" -eq 1 ]]; then
    perm_arg="permission=pull"
    level="read"
  fi
  for attempt in 1 2 3; do
    if gh api -X PUT "/repos/${owner}/${slug}/collaborators/flowwow-sandbox" ${perm_arg:+-f "$perm_arg"} >/dev/null 2>&1; then
      invited=1; break
    fi
    [[ "$attempt" -lt 3 ]] && sleep "$attempt"
  done
  if [[ "$invited" -eq 1 ]]; then
    echo "✓ #2 flowwow-sandbox приглашён на ${owner}/${slug} (${level})"
  else
    echo "❌ #2 не удалось пригласить flowwow-sandbox на ${owner}/${slug}." >&2
    echo "   Если gh auth status показывает, что ты залогинен и у тебя admin на" >&2
    echo "   репо — это мог быть транзиентный сбой gh: просто запусти" >&2
    echo "   ./infra/start.sh ещё раз (скрипт идемпотентен)." >&2
    return 1
  fi
}

# --- early exit: --check-slug-only (для отладки и bats-тестов) ---
if [[ "${1:-}" == "--check-slug-only" ]]; then
  check_slug
  exit $?
fi

# --- early exit: --access-only (для отладки и bats-тестов) ---
if [[ "${1:-}" == "--access-only" ]]; then
  setup_access
  exit $?
fi

# --- early exit: --env-only и --hook-only работают БЕЗ deps/auth checks ---
# (пользователь может отлаживать эти шаги пока разбирается с gh login)
if [[ "${1:-}" == "--env-only" ]]; then
  setup_env
  exit 0
fi

if [[ "${1:-}" == "--hook-only" ]]; then
  setup_hook
  exit 0
fi

# --- early exit для тестов проверок зависимостей ---
CHECK_DEPS_ONLY=false
if [[ "${1:-}" == "--check-deps-only" ]]; then
  CHECK_DEPS_ONLY=true
fi

# --- dependency check ---
check_dep() {
  local name="$1"
  local install_hint="$2"
  if ! command -v "$name" >/dev/null 2>&1; then
    echo "❌ Не найден: $name"
    echo "   Установить: $install_hint"
    return 1
  fi
}

DEPS_OK=true

if ! command -v gh >/dev/null 2>&1; then
  human_err "Не установлен gh CLI." "   На macOS: brew install gh"$'\n'"   На Linux: см. https://cli.github.com/"
fi

if ! command -v gitleaks >/dev/null 2>&1; then
  human_err "Не установлен gitleaks (нужен для pre-commit hook защиты от секретов)." "   На macOS: brew install gitleaks"$'\n'"   На Linux: см. https://github.com/gitleaks/gitleaks#installing"
fi

# jq нужен для построения HMAC-payload в infra/_send-deploy-webhook.sh
# (на CI ubuntu-latest пред-установлен; для локальной отладки требуется явная установка).
check_dep jq "brew install jq" || DEPS_OK=false

if [[ "$DEPS_OK" == false ]]; then
  echo ""
  echo "Установи отсутствующие зависимости и запусти снова."
  exit 1
fi

if [[ "$CHECK_DEPS_ONLY" == true ]]; then
  exit 0
fi

# --- gh auth check ---
CHECK_AUTH_ONLY=false
if [[ "${1:-}" == "--check-auth-only" ]]; then
  CHECK_AUTH_ONLY=true
fi

if ! gh auth token >/dev/null 2>&1; then
  human_err "gh CLI не авторизован." "   Запусти: gh auth login"
fi
# Проверяем активный токен на том же default host, что gh auth token и
# остальные gh api: gh auth status проверяет и посторонние аккаунты/хосты.
# Наличие токена ≠ успешный API-вызов; маркер sandbox не заменяет проверку.
if ! gh api user --silent >/dev/null 2>&1; then
  human_err "Токен GitHub есть, но gh api user не прошёл проверку — проблема авторизации или связи с GitHub." \
    "   Проверь сеть и доступ к GitHub. В Codex запроси сетевое разрешение для исходной команды запуска $0 целиком (аргументы: ${*:-без аргументов}), затем повтори именно эту команду.
   Отдельная проверка gh api user --silent служит диагностикой; её разрешение не распространяется на запуск скрипта.
   Если диагностика указывает на проблему токена — запусти gh auth login."
fi

if [[ "$CHECK_AUTH_ONLY" == true ]]; then
  exit 0
fi

# --- соавтор проекта: подсказка до длинных шагов ---
# Намеренно fail-open: не смогли определить логин или владельца — идём обычным
# путём. Это подсказка, а не защита; защита — гвард внутри setup_access.
# Инверсию `if ! …` не используем: `!` обнуляет $?, и ветка ошибки стала бы
# недостижимой.
#
# «Не смогли определить» обязано включать и HTTP-ошибку: gh печатает тело ответа
# в stdout (см. is_gh_login), поэтому оба значения проверяются по форме. Иначе
# 401 читался бы как «чужой логин» → владельцу печаталось «проект настроен» и
# exit 0 БЕЗ онбординга: без .env и без выданных доступов.
_me="$(gh_login || true)"
_owner="${SANDBOX_OWNER:-$(gh_repo_field owner .owner.login is_gh_login || true)}"
is_gh_login "$_owner" || _owner=""
if [[ -n "$_me" && -n "$_owner" ]] \
   && [[ "$(printf '%s' "$_me" | tr '[:upper:]' '[:lower:]')" \
      != "$(printf '%s' "$_owner" | tr '[:upper:]' '[:lower:]')" ]]; then
  # Владелец-организация (org_admin_state выше) — это не соавтор: у него есть
  # admin на репо, и setup_access ниже скажет ему «продолжаю». Если бы эта
  # подсказка трактовала организацию иначе, админ получил бы «репозиторий
  # принадлежит …» и был бы уведён с пути онбординга ДО того, как setup_access
  # вообще получил шанс выдать доступ flowwow-sandbox — при обычном запуске без
  # флагов инвайт так и не ушёл бы, incident ровно из-за расхождения между двумя
  # гвардами.
  #
  # Неизвестный slug (RC=2 по умолчанию) трактуем наравне с «не определилось» у
  # самого пробника: RC=2 — fail-open, молчим и идём обычным путём, НЕ объявляя
  # владельца соавтором на догадке транзиентного сбоя — тот же принцип, каким уже
  # живёт остальная эта подсказка. Слово «соавтор» произносим только на RC=1 —
  # определённо не организация с admin.
  _slug="${SANDBOX_SLUG:-$(gh_repo_field name .name is_repo_name || true)}"
  is_repo_name "$_slug" || _slug=""
  _org_rc=2
  [[ -n "$_slug" ]] && { org_admin_state "$_owner" "$_slug" && _org_rc=0 || _org_rc=$?; }
  if [[ "$_org_rc" -eq 1 ]]; then
    echo "ℹ️  Похоже, ты соавтор этого проекта, а не его владелец"
    echo "   (репозиторий принадлежит ${_owner}, ты — ${_me})."
    echo
    echo "   Онбординг запускает владелец, и он уже пройден: проект настроен."
    echo "   Тебе из него нужен ровно один шаг — защита от закоммиченного секрета."
    echo "   Делаю его сейчас:"
    echo
    # Хук ставится и соавтору. Просить его «запусти ./infra/start.sh --hook-only»
    # отдельной строкой — не защита: gitleaks в шаблоне живёт ТОЛЬКО как этот
    # pre-commit hook, серверной подстраховки нет (в .github/workflows/ сканера
    # секретов нет), а свежий клон соавтора без хука пропустит ключ в коммит.
    # Ровно тот же довод, на котором стоят сами гварды владельца: контроль,
    # который срабатывает только если человек прочитал предложение, — не контроль.
    # Для владельца тут ничего не меняется: в эту ветку он не попадает (она только
    # при _me ≠ _owner), а на его пути setup_hook зовётся ниже. Сама функция
    # безопасна для не-владельца: читает git rev-parse, не перезатирает чужой хук,
    # пишет только в каталог git hooks (git rev-parse --git-path hooks — см.
    # setup_hook выше; в worktree или при core.hooksPath это не буквально
    # .git/hooks) — ни сети, ни gh, ни .env, ни Secrets.
    setup_hook
    echo
    echo "   Хук стоит в git hooks твоего клона (у каждого свой) и не даст"
    echo "   закоммитить ключ или токен. Больше от онбординга тебе ничего не нужно —"
    echo "   работай над задачей."
    echo "   Что делать соавтору — на странице проекта в Песочнице:"
    echo "   https://sandbox.flowwow.co/me"
    exit 0
  fi
fi

# --- pre-commit hook (gitleaks) ---
# ПЕРЕД setup_env: подсказка выше — не абсолютная защита (fail-open на RC=2 у
# org_admin_state — транзиентный сбой пробника), и сюда можно дойти соавтором
# без .env. setup_env для такого случая завершает скрипт (exit 1, «.env не
# найден») — если бы хук стоял после, соавтор уходил бы без единственной
# защиты от закоммиченного секрета (серверного сканера нет, см. комментарий в
# ветке подсказки выше). setup_hook идемпотентен, чужой хук не перезатирает,
# сети не трогает — порядок безопасен и для владельца.
setup_hook

# --- .env setup ---
setup_env

# --- slug check (repo name = slug) ---
if ! check_slug; then
  exit 1
fi

# --- доступы: #2 пригласить flowwow-sandbox, #3 запросить runner ---
# rc=2 — setup_access уже объяснил пилоту, что не так (не владелец / логин не
# определился). Догадка про admin-права поверх такого отказа противоречит ему:
# «репозиторий не твой» и «проверь свои admin-права» — взаимоисключающие советы.
# Инверсию `if ! …` тут нельзя: `!` обнуляет $?, и код 2 было бы не отличить.
setup_access_rc=0
setup_access || setup_access_rc=$?
if [[ "$setup_access_rc" -eq 2 ]]; then
  exit 1
elif [[ "$setup_access_rc" -ne 0 ]]; then
  human_err "Не удалось выдать доступ flowwow-sandbox к репо." \
    "   Проверь, что у тебя admin-права на репо, и запусти ./infra/start.sh снова."
fi

echo "✓ ОС: $OS"

# --- next steps ---
cat <<'EOF'

──────────────────────────────────────────
✓ Инициализация завершена.

Следующие шаги:
  1. Открой .env, впиши SANDBOX_DEPLOY_TOKEN (из твоего парольного менеджера — токен показывается один раз на admin /welcome, в email его нет) и SANDBOX_SLUG (имя твоего GitHub-репо).
  2. Запусти ./infra/sync-secrets.sh — синхронизирует секреты в GitHub Actions Secrets.
  3. Открой Claude Code или Codex в этой папке и скажи: «запусти онбординг» — агент проведёт по остальным шагам.
──────────────────────────────────────────
EOF
