# Safety rules

Полный свод safety-правил для агента и пилотника. Короткие инварианты — в AGENTS.md.

## 1. Allowlist технологий

Выбирай runtime / фреймворк / БД ТОЛЬКО из этого списка. Если оунер просит выйти за рамки — проговори вслух что инфра пилота этого не поддерживает, и предложи альтернативу из allowlist (или эскалацию к ответственному за платформу).

| Категория | Разрешено | Не рекомендуется / запрещено |
|---|---|---|
| Runtime | Node.js ≥ 24 LTS, Bun ≥ 1.x, Python ≥ 3.11 | Deno (плохо ложится на ghcr.io flow); Node ≤ 22 (Node 20 EOL 2026-04-30; 24 — текущий LTS) |
| Веб-слой (JS) | Vanilla `node:http`, Hono, Fastify | Next.js, NestJS, Nuxt, Remix — допустимы только если оунер явно настаивает (тогда проговори overhead) |
| Веб-слой (Python) | Flask, FastAPI | Django (overhead для пилота) |
| Фронт | Vanilla HTML+JS, HTMX (стартовый дефолт). Vue (через Vite) — когда оправдано, см. сигналы ниже | — |
| Сборщик / UI-фреймворк | Vite + Vue — default-approved (агент выбирает сам, проговорив оунеру; эскалация не нужна). HTMX/Vanilla — стартовый дефолт. | React, Svelte и прочие UI-фреймворки (благословлён ровно один — Vue, чтобы не плодить N наборов паттернов) |
| Хранение | SQLite (`better-sqlite3` для Node, `sqlite3` для Python), файлы в `/data` volume | Поднимать свою внешнюю БД (Postgres, Redis) нельзя — нет в инфре пилота. Read-only доступ (только SELECT) к существующей корпоративной БД возможен: запрашивается у ответственного за платформу через канал «Песочница», выдаётся отдельными реквизитами |
| Бандл | Без бандлера, esbuild, Vite | Webpack (зоопарк зависимостей) |
| Тесты | Vitest, Bun test, pytest, `node:test` | — |

**Когда переходить с HTMX/Vanilla на Vue** (необязательные сигналы, не жёсткий гейт — реши сам, проговори оунеру):
- несколько экранов с client-side routing;
- реактивные таблицы с фильтрами / сортировкой / pagination;
- формы со сложным состоянием и live-валидацией.

Если ничего из этого нет — HTMX/Vanilla. Один фреймворк (Vue) благословлён намеренно: единый набор паттернов, который агент знает и поддерживает.

**Принцип:** список — guidance для агента. Прототип всегда деплоится как HTTP-сервис с `/healthz` (см. `./deploy-contract.md`). Если основная функциональность — не веб (telegram-бот, CLI, scheduled job), всё равно добавляй минимальный HTTP-layer для healthcheck и предъявления статуса.

## 1.1 Blessed library set

Утвержденные библиотеки для типовых задач внутренних инструментов. Не обязательны, но если задача из списка — бери канон, не изобретай.

| Категория | Канон | Оговорки |
|---|---|---|
| Таблицы | TanStack Table (MIT) | — |
| Графики | Chart.js (MIT) | Highcharts требует коммерческой лицензии — по умолчанию не бери. |
| CSV / XLSX | `openpyxl` + stdlib `csv` (Python) / SheetJS `xlsx` (Node, Apache-2.0) | **pandas — только под реальную dataframe-аналитику.** Для «прочитать/записать таблицу» pandas избыточен (тянет numpy, раздувает образ и время сборки). |
| PDF | `pypdf` (Python) / `pdf-lib` (Node) | — |
| DOCX | `python-docx` (Python) / `mammoth` (Node, для DOCX→HTML) | — |

Установка — через стандартный supply-chain слой (§2: `.npmrc` `min-release-age`, `uv.toml` `exclude-newer`). Генерируемые файлы (экспорт XLSX/PDF) пиши в `/data/exports` (см. §1.2 file-upload contract).

## 1.2 Blessed capabilities (паттерны)

Утвержденные паттерны для повторяющихся потребностей. Это паттерны, не либы — реализуй средствами своего стека.

### 1.2.1 Auth и роли (потолок v=1 — shared-secret)

Threat model: песочница VPN-only — VPN это **первый слой** (посторонние не попадают в принципе). App-level auth решает «какой сотрудник что может», а не «не пускать чужих».

- Источник identity: **shared-secret** (SSO/OIDC пилотникам недоступен, отложено).
- Паттерн: пароль (храни **hash** в env, не plaintext) **или** invite-коды + **signed session cookie** + роли `admin` / `editor` / `viewer` в SQLite.
- **Не катай свою крипту** — используй проверенную session-либу своего стека (не самописный HMAC/JWT-парсер).

### 1.2.2 Notifications (только исходящие вебхуки)

- Каналы: **Pachca webhook**, **Telegram-бот**, generic **webhook callbacks**.
- **Telegram:** inbound-вебхук до прототипа не дойдёт — только исходящие вызовы + long-polling `getUpdates` (см. `./audience-and-exposure.md` §2). Egress к `api.telegram.org` идёт через прокси песочницы — см. `./deploy-contract.md` §1.5 (важно для Node `fetch`).
- **Email/SMTP пилотникам недоступен** — это admin-сторона платформы, у тебя нет SMTP-секретов. «Нотификации» = исходящие вебхуки, не email.
- Токены каналов (Telegram bot token, Pachca webhook URL) идут через стандартный секрет-flow: `.env` → `./infra/sync-secrets.sh` → GitHub Secrets → runtime (см. §4).

### 1.2.3 File-upload contract

- Загружаемые файлы — **только в `/data/uploads`**.
- Генерируемые / экспортируемые — **в `/data/exports`**.
- Лимит размера загрузки — явный (конфигурируемый).
- **Extension-allowlist** (разрешённые расширения списком), не blocklist.
- **Запрет исполняемых файлов.**
- `/data` — persistent volume; подпапки `uploads`/`exports` создавай в runtime.
- **Временный файл загрузки — тоже под `/data`, иначе потолок приёма 64 МБ.** Парсер multipart кладёт тело во временный файл системного temp-каталога (Starlette/FastAPI — всегда, всё что больше 1 МБ; `@fastify/multipart` — по явной просьбе, `saveRequestFiles()`), а системный temp в контейнере — это `/tmp`, tmpfs на **64 МБ**. Файл крупнее падает на записи (`No space left on device`) ещё до твоего кода, и в интерфейсе выглядит случайным сбоем. Лечится в `infra/Dockerfile`: `ENV TMPDIR=/data/upload.tmp` плюс `mkdir -p /data/upload.tmp` на старте контейнера — **каталог обязателен**: если его нет, Python молча берёт `/tmp` обратно, и правка выглядит сделанной, не работая (том монтируется в runtime, в образе каталога ещё нет). **Имя с `.tmp` не случайно** — под этой маской ночной бэкап проекта пропускает каталог; назовёшь `tmp` — недогруженные куски попадут и в архив, и в сигнатуру изменений. `TMPDIR` управляет только теми, кто пишет через системный temp: у busboy своих хелперов нет — там место записи выбираешь сам в pipeline, а `toBuffer()` держит файл в памяти и на диск не смотрит вовсе. Оставляешь перед приложением nginx — унеси туда же `client_body_temp_path` и подними `client_max_body_size` (дефолт — 1 МБ, всё крупнее получает `413`).
- **Свой потолок на приём и уборка временных файлов — на тебе.** Перенеся временный каталог на `/data`, ты снял единственный ограничитель, которым раньше служила 64-мегабайтная tmpfs: том персистентный, квоты на нём нет, а диск общий со всеми проектами машины. Ставь явный лимит на размер запроса (`client_max_body_size` в nginx — самый простой барьер), проверяй, что парсер не обрезал данные молча, и убирай недогруженные остатки. Детали сильно зависят от стека — сомневаешься, спроси ответственного за платформу.

### 1.2.4 HTTP-клиент

- Канон: `httpx` (Python) / built-in `fetch` + опционально `ky` (Node).
- Правила: явные **timeouts**, **retries** с backoff, уважение **rate-limits** внешнего API.
- Egress-политика — см. секцию «Sensitive operations» (выданный оунером секрет хоста = standing approval).

## 2. Supply chain protection (Уровень 1)

### 2.1 npm: `.npmrc`

```
min-release-age=7
audit-level=high
fund=false
```

`min-release-age=7` запрещает установку пакетов младше 7 дней. Защищает от свежезалитых вредоносных пакетов (typosquatting на новых именах).

**Scope-ограничения:**
- ❌ НЕ защищает от compromised maintainer (взлом аккаунта известного пакета).
- ❌ НЕ защищает от typosquatting с историей (пакет существовал, но в нём backdoor).
- ❌ НЕ защищает от backdoor в патче давнего пакета.

Это один слой supply-chain защиты, не исчерпывающий щит.

### 2.2 Python: `uv.toml`

```toml
[pip]
exclude-newer = "7 days"
```

Симметрично `.npmrc` для Python-проектов через uv.

### 2.3 Запреты

- ❌ `npm install --ignore-scripts=false` (выключает Уровень 1).
- ❌ Использование `npm install` вместо `npm ci` в CI (lockfile должен быть консистентен).

## 3. Git-конвенции и запреты

> Полная таблица допустимых / блокированных git-операций — §3.2 ниже. Здесь — короткий must-know.

Никогда:
- `git commit --no-verify` — наш custom git-no-verify-guard в `.claude/hooks/` заблокирует (wiring в `.claude/settings.json` для Claude Code и в `.codex/hooks.json` для Codex).
- `git push --force` / `git push --force-with-lease` — на main вообще запрещено; на feature-ветке после открытия PR — тоже (ломает history для cross-review).
- Прямой `git push origin main` — запрещён, всё идёт через PR (merge: `gh pr merge --squash` + `git push origin --delete feature/<slug>`, НЕ `--delete-branch` — из worktree упрётся; см. `./dev-workflow.md` §2.7). Исключение — emergency-revert по явному «ок» оунера (см. `./dev-workflow.md` §3).
- `git config user.*` без явного запроса оунера.
- `git reset --hard` после коммитов, которые видел оунер (потеря истории).
- `gh auth logout`.

Всегда:
- Атомарные коммиты в imperative mood.
- `.env` в `.gitignore` (там уже).
- Политика Auto-commit (см. `./dev-workflow.md` §2.4): агент коммитит после каждой атомарной задачи в feature-ветке.

### 3.1 Обход хуков: единственный путь и почему он такой

Обойти guard можно **только** env-переменной (`CLAUDE_ALLOW_DESTRUCTIVE`, `CLAUDE_ALLOW_GIT_DESTRUCTIVE`, `CLAUDE_ALLOW_SECRETS`, `CLAUDE_ALLOW_WORKDIR`, `CLAUDE_ALLOW_INJECTION`), выставленной **в окружении, из которого запущен агент-тул**. **На пилоте использовать её ЗАПРЕЩЕНО.**

Почему путь именно такой: хук стартует как sibling-процесс агент-харнесса, а не как потомок bash-команды. Поэтому inline-префикс `CLAUDE_ALLOW_X=1 <command>`, который агент может написать сам, хуку **не виден** — переменную выставляет только человек, до запуска тула. Обход намеренно вынесен за пределы досягаемости агента.

- ❌ `CLAUDE_ALLOW_*=1 <command>` — не сработает (и запрещено).
- ❌ `export CLAUDE_ALLOW_*=1` в окружении тула — запрещено политикой.
- ❌ `disableAllHooks: true` в `~/.claude/settings.json` — отключение хуков глобально.
- ❌ Правка `.claude/hooks/**`, `.claude/settings.json`, `.codex/hooks.json` ради снятия блока.

**Маркера-обхода в тексте команды не существует.** Раньше хуки понимали комментарий вида `# claude-bypass: <name>` прямо в команде — это удалено намеренно: команду пишет агент, и такой маркер означал бы, что агент выписывает себе разрешение сам, а защита декоративна. Если увидишь этот синтаксис в старом примере — он больше ни на что не влияет.

`git-no-verify-guard` bypass'а не имеет вообще — ни через env, ни как-либо ещё.

Если хук блокирует то, что ты считаешь legitimate-операцией — остановись и обратись к ответственному за платформу, не обходи.

### 3.2 Recovery boundaries

Какие git-операции разрешены / blocked для пилотника и агента от его имени:

| Операция | Статус | Кто блокирует на Claude Code |
|---|---|---|
| `git revert <hash>` | ✅ Разрешена | — |
| `git reset --soft HEAD~N` | ✅ Разрешена | — |
| `git reset --mixed HEAD~N` (default) | ✅ Разрешена | — |
| `git reset --hard HEAD~N` | ❌ Blocked | git-destructive-guard |
| `git rebase` (non-interactive) | ⚠️ Не блокируется, но избегать (для линейного rebase'а на новую базу) | — |
| `git rebase -i HEAD~N` | ❌ Blocked — концептуально сложно для non-tech, легко всё сломать; force-push блокирован → испорченная локальная история всё равно не доедет до remote | git-destructive-guard |
| `git commit --amend` (до push'а) | ✅ Разрешена | — |
| `git commit --amend` (после push'а) | ❌ Запрещено политикой (форма force-push) | — (текстовое правило) |
| `git commit --no-verify` | ❌ Blocked | git-no-verify-guard |
| `git push --force` / `--force-with-lease` | ❌ Blocked (обе формы: «вежливый» вариант ломает базу diff'а для cross-review так же) | git-destructive-guard |
| `git branch -D <name>` | ❌ Blocked при прямом вызове¹ | git-destructive-guard |
| `git clean -fdx` | ❌ Blocked | git-destructive-guard |
| `git clean -fd` (без `-x`) | ⚠️ Не блокируется, но опасно (затирает untracked) | — |
| `git stash` / `git stash pop` | ✅ Разрешена | — |
| `git cherry-pick` | ✅ Разрешена | — |
| `git checkout -b <branch>` | ✅ Разрешена (см. dev-workflow.md §5.1) | — |
| `git config user.*` | ❌ Запрещено политикой | — (текстовое правило) |
| `gh repo delete` | ⚠️ Только по явному запросу оунера | — |
| `gh auth logout` | ❌ Запрещено политикой | — (текстовое правило) |

¹ `make wt-prune` удаляет локальную ветку сам — но только у worktree, чья origin-ветка уже удалена и чей tip подтверждён merged-PR через `gh`. Хук на это не срабатывает (команда выполняется внутри Makefile, а не в Bash-вызове агента), и это осознанно: удаляется ветка, уже влитая в main. Ручной `git branch -D` остаётся заблокированным.

**Recovery scenarios** (закоммитил `.env`, откат коммита, откат деплоя, `rebase -i` ситуация) — `docs/runbooks/troubleshooting.md`, секции «Git / gitleaks» и «Slug / GitHub / откат».

## 4. Секреты

### 4.1 Никогда

- Не читай `.env` в код приложения через `fs.readFileSync('.env')` — используй `process.env.X` / `os.environ['X']`.
- Не коммить `.env` (`.gitignore` запрещает; gitleaks pre-commit ловит дополнительно).
- Не клади секреты в публичные API responses, логи, error messages.
- Не используй секреты в build-time `RUN` командах Dockerfile.
- Не выводи в `echo` / лог содержимое webhook-payload или его значения (`actor`, `repo`, `run_id` сами по себе не секреты, но `signature` и `nonce` — да; целое тело может попасть в логи Actions при `set -x`, `bash -x`, `curl -v`).
- Не пытайся восстановить deploy-токен через `${X:0:5}...${X: -5}` или подобные prefix/suffix-маски — даже частичное раскрытие сужает пространство атаки и нарушает контракт безопасности платформы. Полный список запрещённых substring-паттернов и почему они утекают мимо маскировки Actions — см. §6 ниже.
- **Не принимай и не записывай значения секретов из сообщений оунера в чате.** Если оунер вставил значение ключа в чат (например, «вот мой `sk-...`, положи в `.env`») — это утечка: текст уходит в логи LLM-провайдера и в локальный transcript сессии. Откажись записывать в `Edit`/`Write`, не повторяй значение в своих ответах. Сообщи оунеру, что этот ключ уже скомпрометирован и требует немедленного перевыпуска у провайдера (revoke старого + create new) — даже если кажется что «никто не увидит», значение уже в логах LLM-провайдера. После того как оунер получит новый ключ, объясни порядок: значение кладёт в `.env` через редактор сам, затем говорит «синхронизируй секреты» — ты запустишь `./infra/sync-secrets.sh`, а он сам обновит GitHub Secrets, перегенерирует и закоммитит `runtime-secrets.txt` и запушит в main. Подробный walkthrough — [`sync-secrets.md`](../runbooks/sync-secrets.md).

### 4.2 Всегда

- Секреты идут через `.env` локально → `gh secret set` (`./infra/sync-secrets.sh`) → GitHub Actions Secrets → webhook payload → `~/sandbox-server/<user>/<project>/.env` runtime.
- Карта хранения секретов и восстановление — `../runbooks/sync-secrets.md`.

### 4.3 Audit-log Sandbox-сервера

Каждый твой webhook к Deploy API — успешный или нет — пишется в audit-log Sandbox-сервера:
- timestamp, твой `actor`/`repo`/`run_id`/`image_ref`/`slug`, `auth_result` (success / bad_signature / nonce_replay / etc.), HTTP-статус, IP-адрес GitHub Actions runner'а.
- Retention (operator-configured retention; in source deployment — 90 days) rolling.
- Plaintext deploy-токен и HMAC-сигнатура **не логируются**.

Что это значит для тебя как пилотника:
- Каждый merge PR в main, который запустил workflow → одна строка в audit-логе платформы (видна ответственному за платформу).
- Если ты подозреваешь компрометацию или странное поведение деплоя — обратись к ответственному; он может посмотреть твою историю в audit-логе.
- Твоя self-service-страница со списком audit-events может появиться позже.

### 4.4 Расширение `.gitleaks.toml` allowlist

Можешь добавлять paths-allowlist в `.gitleaks.toml` для **placeholder-файлов и test fixtures**:

**Разрешено:**
- Файлы с очевидными placeholder-значениями (`EXAMPLE-API-KEY-12345`, `dummy-token-do-not-use`).
- Test fixtures (`tests/fixtures/example-key.txt`, `tests/data/sample-token.json`).
- Документация с примерами (`docs/examples/sample-config.toml`).

**Запрещено:**
- ❌ `useDefault = false` — выключает встроенный gitleaks ruleset, оставляет только пользовательские правила. Снимает основной слой защиты.
- ❌ Regex-маски, ловящие реальные секреты:
  - `regexes = ['''[A-Z0-9]{20,}''']` — поймает реальные API-ключи.
  - `regexes = ['''sk-[a-zA-Z0-9]{40,}''']` — паттерн OpenAI токена.
- ❌ Allowlist'ить уже отозванные секреты — отозванные токены всё равно не должны попадать в публичную историю; ротация не делает безопасным предыдущее raw-значение в коммите.

Если уверен, что нужно расширение, которое попадает в «запрещено» — советуйся с ответственным за платформу.

## 5. Запреты в workflow-скриптах

Правила для `_send-deploy-webhook.sh`, `_poll-deploy-status.sh` и любых других shell-скриптов, вызываемых из workflow:

- Не логировать ни одну часть payload (`actor`, `repo`, `run_id`, `image_ref`, `slug`, `timestamp`, `nonce`, `deploy_id`).
- Не использовать `echo $SANDBOX_DEPLOY_TOKEN` или любые вариации.
- Не использовать `echo $DEPLOY_ID` или вариации (хотя deploy_id не секрет, логирование — антипаттерн: попадает в Actions UI и Search).
- Скрипты используют `set -e`, но НЕ `set -x`.
- Все `curl` без `-v` (silent + show errors: `-sS`).

Запреты `./deploy-contract.md` §2.1 (echo секретов, `set -x`, `curl -v` с Authorization) распространяются и на скрипты; здесь уточнения специфичны для polling-скрипта.

## 6. Секреты в workflow: prefix/suffix-leak

GitHub Actions автоматически маскирует значения GitHub Actions Secrets в логах workflow'а — `echo $OPENAI_API_KEY` в логе будет показано как `***`. **Однако** маскировка работает только на полное значение секрета, не на его подстроки. Вот эти паттерны **утекают**, и их грепом ловит `lint-workflow-self`:

| ❌ Запрещено | ✅ Альтернатива |
|---|---|
| `echo "${OPENAI_API_KEY:0:5}"` (substring) | если нужно отладить — выведи hash через `sha256sum` |
| `echo "${OPENAI_API_KEY: -5}"` (negative offset) | то же |
| `echo "$OPENAI_API_KEY" \| head -c 5` | то же |
| `xxd <<< "$OPENAI_API_KEY"` (hexdump) | не нужен в production workflow |
| `${OPENAI_API_KEY//-/}` (string replace) | не нужен |

**Правило:** **не редактируй `.github/workflows/deploy.yml`**. Этот workflow — контракт с Sandbox-сервером, написан так, чтобы безопасно прокидывать секреты не отображая их. Если думаешь, что нужна правка — обратись к ответственному за платформу (см. `./deploy-contract.md` §2.3 «Что НЕЛЬЗЯ править»). Единственное исключение — перенос новой версии файла из template'а по runbook'у [`update-template`](../runbooks/update-template.md): это версия от ответственного за платформу, применяется как есть; ручные правки поверх по-прежнему запрещены.

Если ты пишешь дополнительный workflow для своего прототипа (например, `.github/workflows/tests.yml` для CI-тестов) — учти: CI линтит только `deploy.yml`; свой дополнительный workflow прогони линтером вручную: `bash infra/_lint-workflow-self.sh .github/workflows/<file>.yml`. Не используй вышеуказанные паттерны.

**Почему это важно:** даже частичное значение (5 символов из 50) даёт злоумышленнику возможность подбора. И главное — логи workflow'а видны всем collaborator'ам твоего репо. Если ты добавил кого-то в репо — он может посмотреть.

См. также: [`sync-secrets.md`](../runbooks/sync-secrets.md) «Карта хранения и восстановление секретов».

## 7. Working directory

Не выходи за пределы `$PWD` репо при операциях fs / shell.

- ❌ `rm -rf ../*`
- ❌ `cat /etc/passwd`
- ❌ `cd ~ && do-something`

Наш custom working-directory-guard в `.claude/hooks/` блокирует — wiring и в `.claude/settings.json`, и в `.codex/hooks.json`. На Codex дополнительно покрывает apply_patch DSL parser (источник + назначение для Move to).

## 8. Sensitive operations — всегда спрашивать оунера

- `rm -rf` любого пути вне `node_modules/`, `.next/`, `dist/`, `build/`, `__pycache__/`, `/tmp/`.
- `npm publish` (этот репо НЕ публикуется в npm).
- Изменение CI workflow (`.github/workflows/*`) — кроме исправлений лога/комментариев. См. также §6 про substring-leak и почему `deploy.yml` неприкосновенен.
- Любые внешние HTTP-запросы (curl / fetch к сторонним API), не упомянутые оунером явно. **Исключение:** если оунер выдал секрет для конкретного хоста (bot token, webhook URL, API-ключ) — это standing approval на этот хост, повторно спрашивать не нужно. Новый хост без секрета и без упоминания оунером — спроси.
- Создание / удаление GitHub Secrets.
- `gh repo edit` (изменение настроек репо).
- **Destructive-SQL во внешней БД** (`DROP TABLE` / `TRUNCATE` / `DELETE FROM` без `WHERE`, `dropdb`, `flushall`), отправленный через `psql` / `mysql` / `mongosh` / `redis-cli` и подобные клиенты — destructive-command-guard блокирует. Локальная SQLite прототипа под это правило не подпадает: `sqlite3 /data/app.db "DROP TABLE …"` — обычная миграция, она проходит, и чтение собственных `.sql`-файлов (`grep`, `cat`) тоже.

## 9. UID convention

Конкретные рекомендации для runtime'ов из allowlist (§1):

| Runtime | Dockerfile-снаряд |
|---|---|
| nginx (nginx-unprivileged base) | `USER 1500` + redirect access/error_log в `/dev/stdout` / `/dev/stderr` (USER 1500 не пишет в `/var/log/nginx/`) |
| Node alpine (`node:24.18.1-alpine`, пин — `./deploy-contract.md` §1.2) | `RUN deluser node && adduser -D -u 1500 app` + `USER 1500` |
| Bun (`oven/bun:1`) | `RUN deluser bun && adduser -D -u 1500 app` + `USER 1500` |
| Python slim (`python:3.11-slim` и новее — примеры Dockerfile в `./deploy-contract.md` §1.3 идут на `3.12-slim`) | `RUN groupadd -g 1500 app && useradd -u 1500 -g app -s /usr/sbin/nologin app` + `USER 1500` |

Если случайно поставил другой `USER` — на production это не проблема (server override). Но на локальном `docker run` без `--user` ты будешь видеть Permission denied при writes в `/data`. Diagnostic: `docker exec <name> id` показывает, что внутри.
