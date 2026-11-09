#!/usr/bin/env bash
# rollback.sh — откат проекта на любую ранее успешно задеплоенную версию через GitHub.
# Механика: ветка-ссылка rollback/<sha7>-<метка> на старом коммите (через API, без локальных объектов)
# + workflow_dispatch штатного deploy.yml → раннер пересобирает тот же коммит и деплоит его
# обычным путём с секретами из GitHub Secrets. Deploy-токен и env-файл проекта НЕ нужны:
# хватает `gh` с правом push — работает и у соавтора. Инструкция агенту: docs/runbooks/rollback.md.
#
# Usage:
#   ./infra/rollback.sh                 # список версий, на которые можно откатиться
#   ./infra/rollback.sh <sha>           # разбор изменений + откат (полный SHA или префикс ≥ 7)
#   ./infra/rollback.sh <sha> --force   # откат несмотря на признаки риска — только после «ок» оунера
# Env: DRY_RUN=1 — разбор и план без создания ветки; GITHUB_REPOSITORY=owner/name — репозиторий
#      (иначе gh repo view); ROLLBACK_WAIT_SEC — потолок ожидания run'а после dispatch (дефолт 90).
# Exit: 0 откат выполнен; 1 отказ или run завершился не успехом; 2 исход неизвестен — run не
#       появился либо ещё идёт (ветка оставлена, снять руками); 3 признаки риска, откат не запущен.
# Bash 3.2 (macOS): без ${var,,}, mapfile, declare -A. Под pipefail — без `| head` на больших выводах.
set -euo pipefail

WORKFLOW="deploy.yml"
WAIT_SEC="${ROLLBACK_WAIT_SEC:-90}"
LIST_ROWS=20

die() { echo "❌ $*" >&2; exit 1; }
usage() { sed -n '8,15p' "$0"; }

# --- args ---
TARGET=""; FORCE=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) die "неизвестный флаг: $arg" ;;
    *) [ -z "$TARGET" ] || die "лишний аргумент: $arg"; TARGET="$arg" ;;
  esac
done

# DRY_RUN — предпросмотр. Принимаем только «1»: DRY_RUN=true/yes с молчаливым боевым откатом —
# худший из возможных исходов для команды, которую runbook велит запускать ДО доклада оунеру.
case "${DRY_RUN:-}" in
  ""|0) DRY=0 ;;
  1)    DRY=1 ;;
  *)    die "DRY_RUN='${DRY_RUN}' не понят: для предпросмотра используй DRY_RUN=1" ;;
esac

# --- preflight ---
for tool in gh jq; do
  command -v "$tool" >/dev/null 2>&1 \
    || die "нужен $tool: brew install $tool (macOS) или sudo apt-get install -y $tool (WSL)"
done
gh auth status >/dev/null 2>&1 || die "gh не залогинен: выполни gh auth login"
REPO="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)}"
[ -n "$REPO" ] || die "не удалось определить репозиторий: запусти из чекаута проекта или задай GITHUB_REPOSITORY=owner/name"

# --- versions ---
# Успешный run deploy.yml = коммит собрался и задеплоился. --limit у gh — число run'ов, не срок,
# поэтому берём с запасом на весь срок хранения run'ов (90 дней). Без --status success: GitHub
# показывает исход ПОСЛЕДНЕЙ попытки run'а, и SHA, чей повторный запуск упал, из фильтра исчез бы,
# хотя деплоился. Порядок — по updatedAt, а не по созданию: re-run старого run'а деплоит его SHA
# позже, чем run создан. Дедуп по headSha.
RUNS_JSON=$(gh run list --repo "$REPO" --workflow="$WORKFLOW" --limit 500 \
  --json databaseId,headSha,headBranch,event,createdAt,updatedAt,displayTitle,status,conclusion,attempt) \
  || die "gh run list не ответил — есть ли у тебя доступ к $REPO?"
# Run с несколькими попытками, последняя из которых не success: спрашиваем прежние попытки по одной
# с конца (редкий путь — обычно ноль запросов). Удачная попытка возвращает SHA в каталог с датой
# ЕЁ завершения, а не последней попытки. Попытка не прочиталась — предупреждаем и идём дальше.
RECOVERED=""
while IFS= read -r r; do
  [ -n "$r" ] || continue
  id=$(printf '%s' "$r" | jq -r '.databaseId'); k=$(( $(printf '%s' "$r" | jq -r '.attempt // 1') - 1 ))
  while [ "$k" -ge 1 ]; do
    att=$(gh api "repos/$REPO/actions/runs/$id/attempts/$k" 2>/dev/null </dev/null) || att=""
    if [ -z "$att" ]; then
      echo "⚠ run $id ($(printf '%s' "$r" | jq -r '.headSha[0:7]')): попытка $k не прочиталась — если деплоилась только она, этой версии в каталоге не будет"
      break
    fi
    if [ "$(printf '%s' "$att" | jq -r '.conclusion // ""' 2>/dev/null || true)" = "success" ]; then
      # Запись без даты в каталог не поставить: "null" сортировался бы выше любой даты — первой строкой.
      u=$(printf '%s' "$att" | jq -r '.updated_at // ""')
      if [ -z "$u" ]; then
        echo "⚠ run $id ($(printf '%s' "$r" | jq -r '.headSha[0:7]')): попытка $k успешна, но без даты — в каталог не попадёт"
        break
      fi
      RECOVERED="$RECOVERED$(printf '%s' "$r" | jq -c --arg u "$u" '.updatedAt = $u')"$'\n'
      break
    fi
    k=$((k - 1))
  done
done <<< "$(printf '%s' "$RUNS_JSON" | jq -c '.[] | select(.status == "completed" and .conclusion != "success" and (.attempt // 1) > 1)')"
VERSIONS=$({ printf '%s' "$RUNS_JSON" | jq -c '.[] | select(.status == "completed" and .conclusion == "success")'; printf '%s' "$RECOVERED"; } \
  | jq -s -c 'sort_by(.updatedAt) | reverse
              | reduce .[] as $r ([]; if any(.[]; .headSha == $r.headSha) then . else . + [$r] end) | .[]')
[ -n "$VERSIONS" ] || die "у $REPO нет ни одного успешного деплоя среди 500 последних run'ов (до 90 дней) — откатывать не на что"
FIRST="${VERSIONS%%$'\n'*}"   # первая запись без `| head`: под pipefail head закрыл бы pipe раньше времени
CURRENT_SHA=$(printf '%s' "$FIRST" | jq -r '.headSha')
CURRENT_TITLE=$(printf '%s' "$FIRST" | jq -r '.displayTitle')

# Каталог знает только удачные run'ы. Деплой, чей run упал по таймауту опроса, мог довестись
# на сервере позже — тогда прод новее каталога. Последний run любого исхода — единственный кандидат
# на «в проде не то, что в каталоге»: не success и на другом SHA → ALT_SHA, вторая сторона разбора.
LAST_JSON=$(gh run list --repo "$REPO" --workflow="$WORKFLOW" --limit 1 --json headSha,conclusion,status,displayTitle 2>/dev/null || echo '[]')
LAST_SHA=$(printf '%s' "$LAST_JSON" | jq -r '.[0].headSha // ""')
LAST_CONCL=$(printf '%s' "$LAST_JSON" | jq -r '.[0].conclusion // ""')
LAST_STATUS=$(printf '%s' "$LAST_JSON" | jq -r '.[0].status // ""')
LAST_TITLE=$(printf '%s' "$LAST_JSON" | jq -r '.[0].displayTitle // ""')
ALT_SHA=""
if [ -n "$LAST_SHA" ] && [ "$LAST_CONCL" != "success" ] && [ "$LAST_SHA" != "$CURRENT_SHA" ]; then ALT_SHA="$LAST_SHA"; fi
warn_last_run() {
  local verb
  [ -n "$LAST_SHA" ] && [ "$LAST_CONCL" != "success" ] || return 0
  if [ "$LAST_STATUS" = "completed" ]; then verb="завершился ${LAST_CONCL:-без исхода}"; else verb="ещё идёт (${LAST_STATUS:-?})"; fi
  echo "⚠ последний run ${LAST_SHA:0:7} ${verb}: если сайт всё же обновился, текущая версия может быть он — сверь с тем, что видишь (docs/runbooks/rollback.md, шаг 1)"
}

print_versions() {
  local total n=0 line
  total=$(printf '%s\n' "$VERSIONS" | grep -c .)
  echo "Версии $REPO, на которые можно откатиться (первая — последний удачный деплой, то есть текущая; дата — когда деплоилась, UTC):"
  while IFS= read -r line; do
    n=$((n + 1))
    [ "$n" -le "$LIST_ROWS" ] || break
    printf '%2d  %s  %s  %s  (%s)\n' "$n" \
      "$(printf '%s' "$line" | jq -r '.updatedAt | sub("T"; " ") | .[0:16]')" \
      "$(printf '%s' "$line" | jq -r '.headSha[0:7]')" \
      "$(printf '%s' "$line" | jq -r '.displayTitle[0:60]')" \
      "$(printf '%s' "$line" | jq -r '.headBranch')"
  done <<< "$VERSIONS"
  [ "$total" -le "$LIST_ROWS" ] || echo "…ещё $((total - LIST_ROWS)) версий; для отката годится любая из каталога (все run'ы: gh run list --workflow=$WORKFLOW --limit 500 — годность цели скрипт проверит сам)"
  echo
  echo "Откат: ./infra/rollback.sh <sha7>   (сперва разбор изменений: DRY_RUN=1 ./infra/rollback.sh <sha7>)"
}

if [ -z "$TARGET" ]; then
  warn_last_run
  print_versions
  exit 0
fi

# --- target ---
TARGET=$(printf '%s' "$TARGET" | tr 'A-Z' 'a-z')
[[ "$TARGET" =~ ^[0-9a-f]{7,40}$ ]] \
  || die "версия задаётся SHA коммита: полный или префикс от 7 символов (список: ./infra/rollback.sh)"
MATCHES=$(printf '%s\n' "$VERSIONS" | jq -c --arg p "$TARGET" 'select(.headSha | startswith($p))')
COUNT=$(printf '%s' "$MATCHES" | grep -c . || true)
case "$COUNT" in
  0) print_versions
     die "версия $TARGET не найдена среди удачных деплоев (500 последних run'ов, до 90 дней). Более старый коммит — revert-коммитом через PR-flow (docs/contracts/dev-workflow.md §3)" ;;
  1) ;;
  *) die "префикс $TARGET подходит нескольким версиям — укажи длиннее" ;;
esac
TARGET_SHA=$(printf '%s' "$MATCHES" | jq -r '.headSha')
TARGET_TITLE=$(printf '%s' "$MATCHES" | jq -r '.displayTitle')
SHA7="${TARGET_SHA:0:7}"
# Последний run упал на самой цели (например, прошлый откат на неё): сравнивать цель с собой нечего,
# а в проде тогда осталось то, что было до него, — первая строка каталога.
[ "$ALT_SHA" != "$TARGET_SHA" ] || ALT_SHA=""
# Цель = текущая по каталогу. Если последний run не success и на другом SHA, в проде может быть он
# (деплой довёлся после таймаута опроса) — тогда откат на последнюю удачную версию осмыслен,
# а разбор ведём против того SHA. Иначе откатывать действительно нечего.
if [ "$TARGET_SHA" = "$CURRENT_SHA" ]; then
  [ -n "$ALT_SHA" ] || die "$SHA7 — это и есть последняя задеплоенная версия, откатывать нечего"
  echo "⚠ по каталогу $SHA7 — текущая версия, но последний run ${ALT_SHA:0:7} не success: если сайт показывает его, откат вернёт последнюю удачную версию. Разбор — против ${ALT_SHA:0:7}."
  CURRENT_SHA="$ALT_SHA"; CURRENT_TITLE="$LAST_TITLE"; ALT_SHA=""
fi
# Ветка уникальна на инвокацию: два одновременных отката на один sha не делят ссылку и run'ы,
# и завершение чужого run'а не снесёт ветку, которая ещё нужна нашему.
RUN_TAG=$(date -u +%Y%m%d%H%M%S)
BRANCH="rollback/$SHA7-$RUN_TAG"
warn_last_run

# --- rollback ---

# --- active deploy guard ---
# Откат встал бы в очередь за идущим push'ем (concurrency в deploy.yml) и задеплоился поверх версии,
# которой в разборе не было. Fail-closed: отказ запроса — тоже стоп.
active_sha() {  # $1 = in_progress | queued
  local out
  out=$(gh run list --repo "$REPO" --workflow="$WORKFLOW" --status "$1" --limit 1 --json headSha -q '.[0].headSha') || return 1
  [ "$out" = "null" ] && out=""
  printf '%s' "$out"
}
for st in in_progress queued; do
  ACTIVE=$(active_sha "$st") || die "не удалось прочитать активные run'ы $WORKFLOW — повтори позже"
  [ -z "$ACTIVE" ] || die "идёт деплой ${ACTIVE:0:7} ($st) — дождись его и повтори: иначе разбор изменений сравнивал бы не с тем, что окажется в проде"
done

# --- diff analysis ---
# GitHub compare — трёхточечный (merge-base → head), поэтому берём обе стороны: цель может быть и
# старше текущей (обычный откат), и новее (возврат после прежнего отката). Ответы — в файлы, не в
# argv (`--argjson` упирается в ARG_MAX задолго до 300 файлов). Классифицируем записи ОБЕИХ сторон:
# один и тот же файл может нести /data/ или отсутствие patch только с одной из них. Пока последний
# run не success (ALT_SHA), в проде может быть он — сравниваем цель и с ним, группы объединяем.
TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT
# Имена переменных перед «ёлочками» — в фигурных скобках: bash в UTF-8-локали читает байты » как
# продолжение имени и падает с unbound variable под set -u (воспроизведено на bash 5.3 и 3.2).
echo "Разбор изменений: $SHA7 «${TARGET_TITLE}» (цель) ↔ ${CURRENT_SHA:0:7} «${CURRENT_TITLE}» (сейчас)"
CURRENTS="$CURRENT_SHA"
if [ -n "$ALT_SHA" ]; then
  echo "  и ↔ ${ALT_SHA:0:7} «${LAST_TITLE}» (последний run, не success — может оказаться в проде); группы риска объединены"
  CURRENTS="$CURRENT_SHA $ALT_SHA"
fi
n=0
for cur in $CURRENTS; do
  n=$((n + 1))
  gh api "repos/$REPO/compare/$TARGET_SHA...$cur" > "$TMPD/a$n.json" || die "не удалось получить compare из GitHub"
  gh api "repos/$REPO/compare/$cur...$TARGET_SHA" > "$TMPD/b$n.json" || die "не удалось получить compare из GitHub"
done
jq -s '{files: (map(.files // []) | add)}' "$TMPD"/[ab]*.json > "$TMPD/compare.json"
TRUNCATED=$(jq -rs 'map(.files // [] | length) | map(select(. >= 300)) | length' "$TMPD"/[ab]*.json)
# Группы риска — по путям; «без диффа» — GitHub не отдал patch (бинарный/большой): содержимое неизвестно;
# «данные» — по patch (пути и формат того, что переживает деплой). Строки "<группа>\t<путь>" без дублей.
CLASSIFIED=$(jq -r '
  .files[]
  | (.filename | ascii_downcase) as $f
  | (if ($f | test("migrat|alembic|prisma|drizzle|schema|models|seed|\\.sql$")) then "schema"
     elif ($f == "runtime-secrets.txt" or $f == ".env.example") then "secrets"
     elif ($f | test("^infra/|^\\.github/workflows/|^\\.dockerignore$")) then "build"
     elif (.patch == null) then "nopatch"
     elif (.patch | test("/data\\b")) then "data"
     else "other" end) + "\t" + .filename' "$TMPD/compare.json" | sort -u)
RISK=0
for group in schema data secrets build nopatch; do
  list=$(printf '%s\n' "$CLASSIFIED" | awk -F'\t' -v g="$group" '$1 == g { print $2 }')
  [ -n "$list" ] || continue
  RISK=1
  case "$group" in
    schema)  echo "⚠ миграции и схема:" ;;
    data)    echo "⚠ данные под /data (путь или формат):" ;;
    secrets) echo "⚠ манифест секретов:" ;;
    build)   echo "⚠ сборка и контракт деплоя:" ;;
    nopatch) echo "⚠ без диффа (бинарный или слишком большой файл — содержимое не проверить):" ;;
  esac
  printf '%s\n' "$list" | sed 's/^/    /'
done
# «Прочее» — только файлы, не попавшие ни в одну группу риска ни с одной стороны.
OTHER=$(printf '%s\n' "$CLASSIFIED" | awk -F'\t' '
  $1 != "other" { risk[$2] = 1; next }
  { other[$2] = 1 }
  END { for (f in other) if (!(f in risk)) print f }' | sort)
OTHER_N=$(printf '%s' "$OTHER" | grep -c . || true)
echo "прочее: $OTHER_N файл(ов)"
[ -n "$OTHER" ] && printf '%s\n' "$OTHER" | awk 'NR <= 20 { print "    " $0 }'
if [ "$TRUNCATED" != 0 ]; then
  echo "⚠ дифф усечён GitHub'ом (≥300 файлов с одной из сторон) — полный разбор только локально"
  RISK=1
fi
echo "Полный дифф: git fetch origin && git diff $TARGET_SHA $CURRENT_SHA"
echo "        или: gh api repos/$REPO/compare/$TARGET_SHA...$CURRENT_SHA --jq '.files[].patch'"
[ -z "$ALT_SHA" ] || echo "     и с ним: git diff $TARGET_SHA $ALT_SHA   (или gh api repos/$REPO/compare/$TARGET_SHA...$ALT_SHA --jq '.files[].patch')"
if [ "$RISK" = 1 ] && [ "$FORCE" != 1 ]; then
  echo "⛔ Найдены признаки риска — откат НЕ запущен. Разбери дифф, доложи оунеру и повтори с --force после его «ок» (docs/runbooks/rollback.md)." >&2
  exit 3
fi
if [ "$DRY" = 1 ]; then
  echo "План: repo=$REPO цель=$TARGET_SHA «${TARGET_TITLE}» ветка=$BRANCH; сейчас ${CURRENT_SHA:0:7} «${CURRENT_TITLE}». DRY_RUN — ничего не создано."
  exit 0
fi

# --- execute ---

# gh workflow run --ref запускает версию deploy.yml ИЗ целевого коммита: без workflow_dispatch там
# dispatch откажет. Проверяем до создания ветки.
WF=$(gh api -H "Accept: application/vnd.github.raw+json" "repos/$REPO/contents/.github/workflows/deploy.yml?ref=$TARGET_SHA") \
  || die "не удалось прочитать deploy.yml версии $SHA7"
printf '%s' "$WF" | grep -q 'workflow_dispatch' \
  || die "версия $SHA7 не поддерживает ручной запуск (в её deploy.yml нет workflow_dispatch) — откат на неё только revert-коммитом через PR-flow"

# Ветка-ссылка — через API, без локальных объектов и без push. Имя уникально на инвокацию (RUN_TAG,
# точность — секунда): «уже существует» = другой откат на тот же SHA в ту же секунду. Ветку с ним
# НЕ делим — завершение его run'а снесло бы её под нашим, ещё не стартовавшим run'ом; отказ.
if CREATE_OUT=$(gh api -X POST "repos/$REPO/git/refs" -f ref="refs/heads/$BRANCH" -f sha="$TARGET_SHA" 2>&1); then
  echo "ветка $BRANCH создана на $SHA7"
elif printf '%s' "$CREATE_OUT" | grep -q "Reference already exists"; then
  die "ветка $BRANCH уже есть — похоже, параллельный откат на $SHA7 в ту же секунду: проверь gh run list --workflow=$WORKFLOW --branch $BRANCH; если это не он, сними ветку (gh api -X DELETE repos/$REPO/git/refs/heads/$BRANCH) и повтори"
else
  die "не удалось создать ветку $BRANCH: $CREATE_OUT"
fi

# Новый run узнаём по id, численно большему baseline (id у GitHub монотонно растут — без разбора дат).
# Baseline — fail-closed: проглоченная ошибка дала бы пустой baseline, и любой run прошёл бы за новый.
latest_run_id() {  # печатает id или пусто; код выхода — от gh
  local out
  out=$(gh run list --repo "$REPO" --workflow="$WORKFLOW" --branch "$BRANCH" --event workflow_dispatch \
    --limit 1 --json databaseId -q '.[0].databaseId') || return 1
  [ "$out" = "null" ] && out=""
  printf '%s' "$out"
}
PREV_RUN_ID=$(latest_run_id) \
  || die "не удалось прочитать run'ы ветки $BRANCH — повтори позже (ветка оставлена, она безвредна; снять: gh api -X DELETE repos/$REPO/git/refs/heads/$BRANCH)"
PREV_RUN_ID="${PREV_RUN_ID:-0}"
gh workflow run "$WORKFLOW" --repo "$REPO" --ref "$BRANCH" \
  || die "dispatch не прошёл (ответ gh выше): у deploy.yml на ветке по умолчанию должен быть workflow_dispatch без обязательных inputs, а у тебя — право push. Ветка $BRANCH оставлена — сними: gh api -X DELETE repos/$REPO/git/refs/heads/$BRANCH"
echo "workflow_dispatch отправлен на $BRANCH, жду run…"
RUN_ID=""; waited=0
while [ "$waited" -lt "$WAIT_SEC" ]; do
  NEW_RUN_ID=$(latest_run_id 2>/dev/null) || NEW_RUN_ID=""
  if [ -n "$NEW_RUN_ID" ] && [ "$NEW_RUN_ID" -gt "$PREV_RUN_ID" ] 2>/dev/null; then RUN_ID="$NEW_RUN_ID"; break; fi
  sleep 5; waited=$((waited + 5))
done
if [ -z "$RUN_ID" ]; then
  echo "run не появился за ${WAIT_SEC}s — проверь Actions: gh run list --workflow=$WORKFLOW --branch $BRANCH. Ветка $BRANCH оставлена: run может встать в очередь позже; снять руками после его завершения — gh api -X DELETE repos/$REPO/git/refs/heads/$BRANCH" >&2
  exit 2
fi
RUN_URL=$(gh run view "$RUN_ID" --repo "$REPO" --json url -q .url 2>/dev/null || echo "run $RUN_ID")
echo "run: $RUN_URL (очередь за идущим деплоем — штатно, concurrency в deploy.yml)"

# Код выхода watch — не вердикт: watch может отказать сам (сеть, fine-grained PAT), пока run идёт.
set +e
gh run watch "$RUN_ID" --repo "$REPO" --exit-status
WATCH_RC=$?
set -e
STATE_JSON=$(gh run view "$RUN_ID" --repo "$REPO" --json status,conclusion 2>/dev/null || true)
STATUS=$(printf '%s' "$STATE_JSON" | jq -r '.status // ""' 2>/dev/null || true)
CONCL=$(printf '%s' "$STATE_JSON" | jq -r '.conclusion // ""' 2>/dev/null || true)
if [ "$STATUS" != "completed" ]; then
  echo "run ещё идёт или его состояние неизвестно (status='${STATUS:-?}', gh run watch rc=$WATCH_RC): дождись — gh run watch $RUN_ID --repo $REPO — и сними ветку руками: gh api -X DELETE repos/$REPO/git/refs/heads/$BRANCH" >&2
  exit 2
fi
# Ветку удаляем только после завершения run'а: actions/checkout тянет refs/heads/<ветка>.
gh api -X DELETE "repos/$REPO/git/refs/heads/$BRANCH" >/dev/null 2>&1 \
  || echo "не удалось удалить ветку $BRANCH — сними руками: gh api -X DELETE repos/$REPO/git/refs/heads/$BRANCH" >&2

if [ "$CONCL" = "success" ]; then
  echo "✓ Откат выполнен: $REPO → $SHA7 «${TARGET_TITLE}» ($RUN_URL)."
  echo "  main не изменился — следующий push задеплоит новую версию снова. Закрепи откат revert'ом через PR-flow (docs/contracts/dev-workflow.md §3)."
  exit 0
fi
echo "❌ Откат не удался: run завершился «${CONCL:-без исхода}» ($RUN_URL). Лог упавшего шага: gh run view $RUN_ID --log-failed | tail -40" >&2
echo "   failed_healthcheck_rolled_back — старая версия не поднялась на текущих данных, работает прежняя;" >&2
echo "   failed_pull / failed_start и прочее — docs/runbooks/troubleshooting.md." >&2
exit 1
