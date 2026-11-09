# Runbook: sync-secrets

**Триггеры от оунера**:
- «синхронизируй секреты»
- «новый API-ключ»
- «обнови ключи в проде»

**Предусловие:** в `.env` лежат валидные значения секретов (все строки заполнены, никаких пустых значений); working tree чистая ИЛИ её состояние можно очистить (детали — в Сценарии B, шаг 1).

**Постусловие:** GitHub Secrets обновлены (`gh secret list` показывает свежие имена), `runtime-secrets.txt` (manifest имён) перегенерирован и закоммичен, push в `main` выполнен, новый деплой триггерится workflow деплоя.

## Сценарий A: оунер на ветке `main`

Используй этот сценарий, когда ты уже находишься на ветке `main`.

**Шаг 1.** Проверь состояние working tree:

```bash
git status --porcelain
```

Допустимые dirty-состояния (скрипт пропустит их сам):
- `runtime-secrets.txt` — в любом состоянии (скрипт его перегенерирует);
- ` D .env.example` / `D  .env.example` / `DD .env.example` — удаление шаблона после онбординга (первый запуск).

Если видишь другие изменения — попроси оунера закоммитить или откатить их до запуска синхронизации.

NB: **модификация** `.env.example` (`M .env.example`) НЕ разрешена — `.gitleaks.toml` allowlist'ит `.env.example`, и pre-commit gitleaks не поймает случайно вписанные туда секреты.

**Шаг 2.** Запусти скрипт:

```bash
./infra/sync-secrets.sh
```

> **Не делай diagnostic-проверок перед запуском.** Не проверяй наличие `.env`, `gh auth status`, текущую ветку и т.п. отдельными командами «чтобы осмотреться» — скрипт сам делает весь preflight (ниже) и печатает результат. Любая bash-команда, упоминающая `.env` (даже `ls -la .env` рядом с `echo`-заголовком), блокируется хуком `secret-leak-guard` — это by design, не баг и не повод что-то обходить. Сразу запускай скрипт и читай его вывод.

Скрипт:
1. **Preflight** (ДО любых мутаций GitHub Secrets):
   - Проверяет что ты на ветке `main`.
   - Проверяет что working tree чистая (allowlist: `runtime-secrets.txt` + удаление `.env.example`).
   - `git fetch origin` + сравнивает `HEAD` с `origin/main` (любое расхождение блокирует деплой).
   - Если любая проверка не прошла — exit 1, GitHub Secrets не тронуты.
2. **Парсит `.env`** в python-dotenv-совместимом формате: `KEY=value`, `KEY="quoted"`, `KEY='single'`, `export KEY=value`, whitespace вокруг `=`, escape sequences (`\n`/`\r`/`\t`/`\"`/`\\`) в double-quoted, `\\`/`\'` в single-quoted, inline-комментарии после value.
3. **Валидирует** что все ключи имеют непустое значение (inline-комментарии типа `KEY=  # placeholder` правильно treat'ятся как empty — НЕ как secret-value!).
4. **Перегенерирует** `runtime-secrets.txt` — список **имён** ключей (не значений), отфильтрованных от системных префиксов.
5. **Загружает** значения в GitHub Actions Secrets через `gh secret set` (stdin pipe — plaintext не попадает в process args / audit logs). Синкаются ВСЕ непустые ключи из `.env` кроме GitHub-reserved (`GITHUB_*`, `ACTIONS_*`, `RUNNER_*`).
6. **Проверяет self-hosted runner** и при необходимости провижинит: смотрит список runner'ов репо; если подходящий уже зарегистрирован — идёт дальше; если нет — запрашивает провижининг у платформы (`POST <Deploy API>/runner/provision` с Bearer deploy-токеном из `.env`) и ждёт появления runner'а online (до 120 с). **При сбое этого шага скрипт выходит с exit 1: Secrets УЖЕ обновлены, но commit/push НЕ сделаны — деплой не запущен.**
7. **Коммитит** rotation marker. Subject выбирается по содержимому commit'а:
   - Если staged manifest update — `chore: rotate runtime secrets (manifest updated)`.
   - Если staged `.env.example` deletion (первый запуск после онбординга) — `chore: rotate runtime secrets + finalize onboarding` (или с suffix `(manifest updated)` если ещё и manifest изменился).
   - Иначе — `chore: rotate runtime secrets`.
8. **Push'ит** в `origin main` — это триггерит workflow деплоя.

**Шаг 3.** Покажи оунеру ссылку для наблюдения за деплоем:

```bash
gh run watch
```

Или сообщи: «Готово. Деплой запущен — через ~1-2 минуты новые ключи будут работать в production. Следить за прогрессом: `gh run watch` или вкладка Actions в репо на GitHub».

## Сценарий B: оунер на feature-ветке, просит обновить ключи в проде

Используй этот сценарий, когда ты находишься на feature-ветке (`git symbolic-ref --short HEAD` ≠ `main`). Скрипт сам остановится с предупреждением при попытке запустить его на non-main ветке.

**Шаг 1.** Проверь состояние working tree на feature-ветке:

```bash
git status --porcelain
```

Если есть незакоммиченные изменения — не переключайся. Попроси оунера решить с ними: закоммитить в текущую feature-ветку или откатить. Переключение с грязным деревом риск потери работы.

**Шаг 2.** Запомни имя текущей feature-ветки и переключись на `main`:

```bash
current_branch=$(git symbolic-ref --short HEAD)
git checkout main && git pull --ff-only
```

Если `git pull --ff-only` упал с «Not possible to fast-forward» — местный `main` расходится с `origin/main`; разберись с этим (обычно: `git fetch origin && git reset --keep origin/main`) прежде чем запускать ротацию.

**Шаг 3.** Запусти скрипт:

```bash
./infra/sync-secrets.sh
```

Скрипт проверит что `HEAD == origin/main` перед commit+push. Если нет — остановится с подсказкой; повтори `git pull --ff-only` и запусти снова.

**Шаг 4.** Вернись на feature-ветку:

```bash
git checkout "$current_branch"
```

**Шаг 5.** Покажи оунеру ссылку:

```bash
gh run watch
```

Или сообщи: «Ключи обновлены. Деплой запущен — через ~1-2 минуты production использует новые значения. Вернулся на ветку `<feature_branch>`. Следить: `gh run watch`».

## Когда что-то пошло не так

**Working tree не чистая → скрипт остановился с `❌`**

Симптом: скрипт вывел «❌ В working tree есть незакомиченные изменения...» и завершился с кодом 1. GitHub Secrets ещё не тронуты — повторный запуск идемпотентен.

Действие: закомить или откатить лишние изменения, затем повторить `./infra/sync-secrets.sh`. Допустимые пути для auto-commit — только `runtime-secrets.txt` и удаление `.env.example` (deletion `D`, не modification `M`). Остальное скрипт не тронет.

---

**`gh secret set` падает с ошибкой авторизации**

Симптом: строки «`✗ failed to set KEY_NAME (gh ошибка — auth, branch protection или зарезервированное имя)`» в выводе; итоговая строка «`❌ N секрет(ов) не удалось обновить в GitHub Secrets`», exit 1. **GitHub Secrets частично обновлены** (первые N ключей до failure'а).

Действие:
```bash
gh auth status        # проверить текущую авторизацию
gh auth login         # если «not logged in» — войти заново (GitHub.com → HTTPS → Login with web browser)
```
После — повторить `./infra/sync-secrets.sh`. `gh secret set` идемпотентен — повторный sync перезапишет всё ещё раз (не страшно).

---

**Runner не поднялся за timeout / GitHub не выдал registration-token**

Симптом: одно из сообщений шага проверки runner'а — «❌ Runner не появился online за 120с...», «❌ Не удалось получить registration-token от GitHub», «❌ Deploy API отклонил запрос на провижининг runner'а» — exit 1. **GitHub Secrets УЖЕ обновлены**, но commit/push не сделаны — деплой не стартовал.

Действие:
- нет registration-token → `gh` должен иметь admin-права на репо: `gh auth login`, потом повтори;
- провижининг отклонён или runner не появился online → проверь `SANDBOX_DEPLOY_TOKEN` в `.env`; если повторяется — обратись к Flowwow (это не проблема твоего кода).

После устранения причины перегони `./infra/sync-secrets.sh` — он идемпотентен: перезапишет Secrets и доведёт commit + push (запустит деплой).

---

**В `.env` нет `SANDBOX_DEPLOY_TOKEN`**

Симптом: «❌ SANDBOX_DEPLOY_TOKEN не задан в .env — он нужен, чтобы запросить runner», exit 1 на шаге проверки runner'а. GitHub Secrets уже обновлены, деплой не запущен.

Действие: токен выдаётся при онбординге и живёт в `.env` (см. [runbook:onboarding](./onboarding.md), инвариант №3 в AGENTS.md и карту хранения ниже). Оунер вписывает его в `.env` через редактор (не через чат), затем повтори `./infra/sync-secrets.sh`.

---

**Значение ключа передано в чате**

Симптом: оунер написал в сообщении что-то вроде «вот мой ключ: `sk-proj-abc123...`».

Действие: **не записывай значение** через `Edit`/`Write`, не повторяй его в ответе. Сообщи оунеру: этот ключ скомпрометирован (попал в логи LLM-провайдера) и требует перевыпуска. Инструкция:
1. Иди к провайдеру, отзови (revoke) старый ключ.
2. Выпусти новый, скопируй в парольный менеджер.
3. Открой `.env` через редактор (не через чат), замени значение.
4. Скажи «синхронизируй секреты» — я запущу `./infra/sync-secrets.sh`.

Подробнее: [contract:safety-rules](../contracts/safety-rules.md) инвариант 8.

---

**Пустые значения в `.env`**

Симптом: «❌ N секрет(ов) с пустым значением в .env»; скрипт не запустил деплой (exit 1). GitHub Secrets ещё не тронуты — повторный запуск идемпотентен.

Действие: открой `.env`, заполни недостающие значения, повтори скрипт.

NB: placeholder вида `KEY=  # get from console.openai.com` — это **пустое значение** (inline-комментарий правильно отфильтрован парсером). Если видишь такой ключ в списке empty — впиши реальное значение вместо placeholder'а.

---

**Скрипт говорит `❌ Ты на ветке X, а не на main`**

Симптом: скрипт вывел «❌ Ты на ветке 'X', а не на main», завершился с кодом 1. GitHub Secrets ещё не тронуты — повторный запуск идемпотентен.

Действие: переходи к Сценарию B (шаги 2–5 выше), скрипт намеренно блокирует деплой с non-main ветки.

---

**Local main расходится с origin/main**

Симптом: «❌ Local main не синхронизирован с origin/main» + отличающиеся SHA, exit 1. GitHub Secrets ещё не тронуты — повторный запуск идемпотентен.

Действие: `git pull --ff-only`; если не fast-forward — разберись с расхождением, затем повтори `./infra/sync-secrets.sh`. Скрипт намеренно блокирует деплой чтобы не затащить посторонние коммиты вместе с ротацией секретов.

---

**Push отклонён (non-fast-forward)**

Симптом: «✗ Не получилось запустить деплой (нет прав / branch protection / network)» на финальном шаге. Скрипт сам откатывает локальный rotation-коммит (`git reset --keep origin/main`) и завершается с exit 1. **GitHub Secrets уже обновлены**, деплой не запущен.

Действие: обычно в `origin/main` кто-то запушил между preflight-fetch'ем скрипта и его push'ем. Сделай `git pull --ff-only` и перегони `./infra/sync-secrets.sh` — он заново перезапишет Secrets, закоммитит rotation marker и запушит. Если причина не в race (нет прав / branch protection) — разберись с ней; повторный запуск в любом случае безопасен.

---

**Workflow упал после push**

Симптом: `gh run watch` показывает failed workflow.

Действие: переключись на [runbook:troubleshooting](./troubleshooting.md).

---

**`runtime-secrets.txt` пустой после sync**

Симптом: файл сгенерирован, но имена ключей в нём отсутствуют.

Возможная причина: имя ключа не соответствует шаблону `^[A-Z][A-Z0-9_]{0,63}=` (скрипт фильтрует строки этим regex перед генерацией manifest'а). Также фильтруются системные имена: `SANDBOX_*`, `GITHUB_*`, `RUNNER_*`, `CI`, `PATH`, `HOME`, `USER`, `SHELL`.

Действие: проверь написание ключей в `.env` — они должны быть БОЛЬШИМИ_БУКВАМИ_С_ПОДЧЁРКИВАНИЯМИ. Исправь и повтори.

## Карта хранения и восстановление секретов

Где живёт каждый секрет и как восстановить при потере.

| Секрет | Где хранится | Как восстановить |
|---|---|---|
| `SANDBOX_DEPLOY_TOKEN` | (1) `.env` локально (chmod 600); (2) GitHub Actions Secrets каждого репо; (3) Sandbox-сервер (encrypted + sha256-хеш для аудита) | Парольный менеджер. Если потерян — self-service ротация через admin (lifecycle токена — `../contracts/deploy-contract.md` §6). |
| Runtime app-секреты (`OPENAI_API_KEY`, `TELEGRAM_BOT_TOKEN`, …) | (1) `.env` локально; (2) GitHub Actions Secrets; (3) `/opt/sandbox/projects/<slug>/.env` на сервере (chmod 600) | Парольный менеджер / новый ключ у провайдера. Sandbox-сервер значения обратно не отдаёт. |
| LLM-токены тула (Claude Code, Codex) | OS keychain (управляется тулом) | Re-login в UI тула. |

**Принципы:**
- **Парольный менеджер обязателен** (фиксируется в self-attestation при онбординге). Без него потеря deploy-токена = ротация через admin.
- **GitHub Actions Secrets — write-only:** через UI можно поменять / удалить, но не посмотреть существующее значение.
- **Один deploy-токен на все твои прототипы** — тот, что выдан admin при онбординге; для нового репо новый токен не запрашивай, переиспользуй (`cp .env.example .env`, впиши `SANDBOX_DEPLOY_TOKEN` через редактор — не через чат — и «синхронизируй секреты»).
- **Inspection активных runtime-секретов:** `https://sandbox.flowwow.co/me/projects/<slug>/secrets` — список **имён** ключей (с датами установки), без значений.

**Если случайно закоммитил `.env`** (не должно случиться — `.gitignore` + gitleaks pre-commit):
1. НЕ пушь.
2. `git reset HEAD~1` — отменить коммит, файлы остаются в рабочем дереве (для ещё-не-закоммиченного staged-случая достаточно `git restore --staged .env`).
3. `git rm --cached .env` (убрать из индекса), затем закоммить без него.
4. Если уже запушил — ротируй ВСЕ секреты из файла у провайдеров; deploy-токен — через admin.

## Связанные runbook'и и контракты

- [runbook:onboarding](./onboarding.md)
- [runbook:troubleshooting](./troubleshooting.md)
- [contract:safety-rules](../contracts/safety-rules.md) — инвариант 8 (секреты из чата не записывать)
- [contract:deploy-contract](../contracts/deploy-contract.md) §6 — lifecycle `SANDBOX_DEPLOY_TOKEN`
