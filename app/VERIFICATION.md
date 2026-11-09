# Локальная проверка — 2026-11-09

Это проверка Docker на рабочей машине. Серверная песочница не изменена.
GitHub Actions и репозиторий автотестов не изменены.

| Проверка | Результат |
|---|---|
| `docker compose … config --quiet` | exit 0 |
| Запуск API и UI | оба `healthy` |
| `docker compose … exec -T gateway nginx -t` | успешно |
| HTTPS `/allure-docker-service/version` | Allure 2.44.0 |
| UI HTML и `/allure-docker-service-ui/config` | доступны; HTTPS public API origin |
| UI JavaScript и CSS | загружаются с того же HTTPS origin; без пароля HTTP 401 |
| Нет пароля / неверный пароль | HTTP 401 |
| HTML отчёта и JSON отчёта без авторизации | HTTP 401 |
| Первый multipart upload с `force_project_creation=true` | проект создан |
| Загрузка в двух партиях | данные объединены в один запуск |
| Вложения PNG и текст 1 600 000 байт | получены из отчёта; точное совпадение байтов |
| Повторная генерация после `clean-results` | два отдельных отчёта; две записи history-trend |
| Проекты API и WEB UI | один passed API-тест / один отдельный failed UI-тест |
| `clean-results` после генерации | оба отчёта API и отчёт UI доступны |
| Пересоздание API-контейнера | все три предыдущих отчёта доступны |
| Backup и восстановление в другой volume | отчёты и история присутствуют |
| `python3 -m compileall -q …`, `git diff --check` | exit 0 |

Основной интеграционный тест: `python3 app/smoke_test.py`, exit 0,
`Ran 1 test … OK` (сценарий из нескольких последовательных API-операций).
Команды запуска и резервного копирования выполнены как в [README](README.md).

Проекты для просмотра успешной проверки:

- `smoke-76d8d21fc4b5-api`, отчёты `1` и `2`.
- `smoke-76d8d21fc4b5-web-ui`, отчёт `1`.

Рабочие данные: volume `allure-local_projects`.
Проверка восстановления: отдельный volume `allure-restore_projects`.
Локальный архив: `app/data/backups/projects.tar.gz` (не в Git).

Остаётся совместная проверка в браузере владельца: вход, навигация UI, картинки,
история, Console/Network без CORS/mixed content. HTTP-проверки этого не заменяют.
Проверка реального job container, workflow YAML и серверного HTTPS отложена
по указанию владельца до следующего этапа.

Независимое ревью нашло один недочёт в инструкции запуска: перед smoke-тестом
нужно дождаться готовности API/UI. Команды дополнены `--wait --wait-timeout 120`.
Других блокирующих замечаний не найдено.
