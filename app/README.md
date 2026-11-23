# Allure: локальная проверка

Allure Docker Service **2.44.0**, UI **7.0.3**, Nginx **1.28.0-alpine**.
Все образы закреплены тегом и digest. Образ сервиса `2.46.1` отсутствует в registry;
сервер использует Allure 2.44.0. Это отдельный локальный Compose-проект `allure-local`.
Это описание исходного локального Compose. Серверная адаптация в один контейнер:
[SANDBOX.md](SANDBOX.md). Workflow автотестов не меняется.
Выполненные проверки: [VERIFICATION.md](VERIFICATION.md).

## Запуск

Команды выполняются **из корня feature-worktree**:

```bash
python3 app/init_local.py
docker compose --env-file .env -f app/compose.yml config --quiet
docker compose --env-file .env -f app/compose.yml up -d --wait --wait-timeout 120
docker compose --env-file .env -f app/compose.yml ps
docker compose --env-file .env -f app/compose.yml exec -T gateway nginx -t
python3 app/smoke_test.py
```

Нужны Docker с Compose v2+, Python 3 и OpenSSL 3. Первый шаг создаёт случайный
пароль, локальный `.env`, хеш пароля и самоподписанный сертификат на 30 дней.
Повторный запуск инициализации останавливается, не перезаписывая данные.
Для последующих запусков выполняйте только `up -d --wait --wait-timeout 120`.

Откройте **https://localhost:8443/allure-docker-service-ui/**.
Браузер предупредит о самоподписанном сертификате: разрешите исключение **только
для этого локального адреса**. Проверки Python доверяют конкретному созданному
сертификату и не отключают проверку TLS. Доверие сертификата в системе скрипт не меняет.

Логин `allure`, пароль смотрите в `.env` **в корне этого worktree**.
Не путайте его с `.env` основного репозитория, содержащим deploy-токен.
Не отправляйте содержимое этих файлов в чат. Все секреты, ключи и хеши игнорируются
Git; `app/data` также исключён из Docker build context.

Доступен только `127.0.0.1:8443`. Порты API 5050 и UI 5252 не публикуются.
Контейнеры API/UI подключены только к внутренней Docker-сети.
Все маршруты Nginx, включая API, HTML отчётов и вложения, защищены Basic Auth.
Сервисы используют `restart: unless-stopped`.

## Что проверить в браузере

1. Войти в UI, открыть один из проектов `smoke-…-api`.
2. Открыть оба запуска; в последнем проверить историю и тренд из двух запусков.
3. В тесте `API smoke case` открыть Screenshot и Large log.
4. В проекте `smoke-…-web-ui` убедиться, что есть один отдельный упавший тест.
5. В DevTools → Network/Console проверить загрузку интерфейса и отсутствие CORS,
   mixed content и ошибок API. В приватном окне проверить запрос пароля.

`smoke_test.py` создаёт уникальные тестовые проекты и оставляет их для просмотра.
Он проверяет версию Allure 2, HTTPS, конфигурацию UI, 401 без пароля и с неверным
паролем, загрузку multipart в двух партиях, автосоздание проекта, точное содержимое
PNG и файла >1 МБ, историю двух запусков, независимость API/UI и сохранение отчётов
после `/clean-results`. Проверка не запускает pytest/Qase и не обращается к боевым проектам.

## Хранение и ограничения

Volume `allure-local_projects` смонтирован в `/app/projects`: результаты, отчёты
и история переживают пересоздание контейнеров. Настройки:

```text
KEEP_HISTORY=1
KEEP_HISTORY_LATEST=15
CHECK_RESULTS_EVERY_SECONDS=NONE
```

Отчёты генерируются только через API. Nginx принимает тело запроса до 256 МиБ,
таймаут загрузки/генерации — 300 секунд. На реальных данных нужно проверить достаточность
лимита. Неограниченные POST и отключение проверки сертификатов не требуются.

В API-ответах `report_url` сохраняется HTTPS и внешний порт благодаря `TLS=1`
и передаче исходного `Host`. `ALLURE_DOCKER_PUBLIC_API_URL` равен `ALLURE_ORIGIN`
без суффикса API; встроенный путь `/allure-docker-service` добавляется самим UI.
Оба сервиса работают на одном origin, отдельная настройка CORS не нужна.

## Остановка и обновление

```bash
docker compose --env-file .env -f app/compose.yml down
# Volume сохраняется. Не добавляйте --volumes / -v.
docker compose --env-file .env -f app/compose.yml up -d --wait --wait-timeout 120
```

Для обновления сначала сделайте резервную копию. Замените тег **и digest** выбранного
образа в `compose.yml`, затем:

```bash
docker compose --env-file .env -f app/compose.yml pull
docker compose --env-file .env -f app/compose.yml up -d --wait --wait-timeout 120
python3 app/smoke_test.py
```

При откате верните прежние тег и digest и выполните `up -d`. Не запускайте старую
версию поверх данных, формат которых изменила новая: сначала восстановите копию.
После пересоздания API/UI перезапустите gateway, чтобы Nginx обновил их IP:

```bash
docker compose --env-file .env -f app/compose.yml restart gateway
```

## Резервная копия

Остановите **только этот Compose-проект** и сохраните volume в игнорируемой папке.
Архив содержит результаты и вложения: обращайтесь с ним как с внутренними данными.

```bash
mkdir -p app/data/backups
docker compose --env-file .env -f app/compose.yml stop
docker compose --env-file .env -f app/compose.yml run --rm --no-deps --user 0 \
  --entrypoint sh -v "$PWD/app/data/backups:/backup" allure \
  -c 'umask 077; tar -czf /backup/projects.tar.gz -C /app/projects .'
docker compose --env-file .env -f app/compose.yml start
```

Перед повторным бэкапом переименуйте `projects.tar.gz`, чтобы не перезаписать его.
Храните копию отдельно от Docker-хоста. `.env` и `app/data/tls`/`htpasswd`
сохраняются отдельно в защищённом хранилище, не в Git.

Восстановление — в **новый пустой volume**, не поверх рабочих данных:

```bash
docker volume create allure-restore_projects
docker run --rm --network none --user 0 --entrypoint tar \
  -v allure-restore_projects:/restore \
  -v "$PWD/app/data/backups:/backup:ro" \
  frankescobar/allure-docker-service:2.44.0@sha256:dc171ec796d58e133f0258d4934066747434c99bc2e35ff561269b81b27285b1 \
  -xzf /backup/projects.tar.gz -C /restore
```

Для переключения на восстановленные данные укажите имя нового volume в конфигурации
Compose, остановите проект и пересоздайте его. Старый volume сохраняйте до проверки.

## Последующий перенос на сервер

Трёхконтейнерный Compose используется локально. Для песочницы владелец согласовал
отдельную упаковку в один контейнер; конфигурация и проверки — в [SANDBOX.md](SANDBOX.md).

При переносе именно Compose на отдельный сервер замените локальный сертификат сертификатом доверенного CA для реального
домена, задайте `ALLURE_ORIGIN=https://reports.example.com` в серверном `.env`
и направьте существующий HTTPS reverse proxy на gateway. Домен в коде не зашит.
Не публикуйте API/UI напрямую и не переносите локальный пароль в production.
Внутренний контур должен быть достижим из job container вашего runner.
Размер вложений, ресурсы сервера и актуальность upstream-образов проверяются до переноса.

## GitHub Actions — отдельный следующий этап

По текущему указанию владельца workflow не изменяется. Когда вернёмся к интеграции:

- Variable `ALLURE_BASE_URL` — HTTPS origin реального сервера.
- Secrets `ALLURE_BASIC_AUTH_USER`, `ALLURE_BASIC_AUTH_PASSWORD` — серверная учётная запись.
- Для каждого окружения и набора тестов — отдельный проект и `concurrency` с
  `cancel-in-progress: false`, общий для всех писателей в этот проект.
- После существующего Upload Allure results: `/clean-results` → multipart
  `/send-results?force_project_creation=true` партиями → `/generate-report` → Summary.
- Публикация после успешных и упавших тестов, пропуск отсутствующих результатов,
  `continue-on-error: true` только у публикации; команды pytest, Qase и reusable OpenAPI сохраняются.
- Доступность Python/curl проверяется именно в существующем job container, а не в этом стенде.

Документация: [Allure Docker Service](https://github.com/fescobar/allure-docker-service),
[Allure Docker Service UI](https://github.com/fescobar/allure-docker-service-ui).
