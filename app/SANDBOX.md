# Allure в серверной песочнице

Целевой адрес: **https://allure.flowwow.co/allure-docker-service-ui/** (корпоративная сеть/VPN).
Окончательный статус деплоя проверяется в Actions и через `/healthz`.

Владелец согласовал один контейнер вместо серверного Compose. API берётся из
закреплённого `frankescobar/allure-docker-service:2.44.0`, готовые файлы UI — из
`frankescobar/allure-docker-service-ui:7.0.3`. Node в runtime не запускается.
Nginx обслуживает UI и проксирует API, слушающий только `127.0.0.1:5050`.
Внешний порт — `$PORT`, HTTPS завершает reverse proxy песочницы.

UI, API и отчёты закрыты Basic Auth. Обязательный `/healthz` открыт.
Корневой `/` только перенаправляет на защищённый UI, не отдавая содержимое сервиса.
Пароль хранится в `.env` **основного checkout** и синхронизируется только через `infra/sync-secrets.sh`.
Он отличается от локального пароля. В образе и Git значений секретов нет.

Необходимые runtime-переменные:

| Имя | Назначение |
|---|---|
| `ALLURE_ORIGIN` | HTTPS origin без пути; в песочнице `https://allure.flowwow.co` |
| `ALLURE_BASIC_AUTH_USER` | общий логин команды |
| `ALLURE_BASIC_AUTH_PASSWORD` | отдельный серверный пароль |

Никогда не запускайте `sync-secrets.sh` с локальным тестовым `.env` worktree:
его значения предназначены для localhost. Для сервера используется основной checkout.

`/app/projects` и upstream static/projects ссылаются на `/data/projects`.
История: `KEEP_HISTORY=1`, `KEEP_HISTORY_LATEST=10`; генерация только через API.
Временные файлы загрузок, Nginx и Java находятся в `/data/*.tmp`, чтобы не упираться
в 64 МиБ `/tmp`. Лимит одного POST 256 МиБ, таймаут генерации 300 секунд.
Для больших реальных запусков потребуется проверить ресурсы сервера.
Локально итоговый образ занимает около 643 МБ: официальный upstream включает Java
и Allure. Это превышает мягкий ориентир шаблона 200 МБ, но не блокирует deploy.

Супервизор завершает контейнер при падении API/Nginx и передаёт SIGTERM дочерним
процессам. Данные сохраняются в `/data`. Экспериментальные локальные проекты
не переносятся на сервер автоматически.

## Проверка образа с ограничениями песочницы

Из корня worktree, где уже выполнен `python3 app/init_local.py`:

```bash
python3 -m unittest discover -s app -p 'test_*.py'
docker compose --env-file .env -f app/compose.sandbox.yml config --quiet
docker compose --env-file .env -f app/compose.sandbox.yml build
docker compose --env-file .env -f app/compose.sandbox.yml up -d --wait --wait-timeout 120
SMOKE_ORIGIN=https://localhost:9443 python3 app/smoke_test.py
```

Открыть https://localhost:9443/allure-docker-service-ui/. Локальные учётные данные
те же, что для стенда на 8443. Preview ограничен 0.5 CPU, 512 МиБ RAM, 256 PID,
UID 1500, read-only rootfs, tmpfs 64 МиБ, без capabilities.
Отдельный TLS-контейнер в этом preview имитирует HTTPS proxy платформы;
в песочницу отправляется только образ `sandbox`.

## Обновление, проверка и откат

Изменения идут через feature-ветку, локальную проверку, независимое ревью и PR.
Штатный `.github/workflows/deploy.yml` не меняется. После squash merge проверить
свежий deploy-run, `/healthz`, 401 без Basic Auth и UI с авторизацией.
Не выводить заголовок Authorization или пароль в логах.

Для интеграционной проверки настоящего сервера из feature-worktree:

```bash
SMOKE_SETTINGS_FILE=/home/art/code/allure/.env \
SMOKE_ORIGIN=https://allure.flowwow.co python3 app/smoke_test.py
```

Тест использует системное доверие TLS, создаёт уникальные `smoke-*` проекты,
проверяет вложения, историю двух запусков и изоляцию API/WEB UI. GitHub Actions
автотестов не меняются и тесты pytest/Qase не запускаются.

Откат приложения — по [runbook rollback](../docs/runbooks/rollback.md).
Перед изменением формата данных нужна отдельная резервная копия `/data/projects`.
У агента нет shell-доступа к серверу: серверное резервное копирование и восстановление
согласовываются с администратором. Локальная проверка архивирования описана в
[README](README.md), её команды нельзя считать командами для доступа к серверу.
