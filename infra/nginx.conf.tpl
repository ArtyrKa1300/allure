# nginx.conf template — PORT is substituted at container startup via envsubst.
# Based on nginx-unprivileged defaults; all temp paths are in /tmp (tmpfs).

worker_processes auto;

error_log /dev/stderr notice;
pid       /tmp/nginx.pid;

events {
    worker_connections 1024;
}

http {
    # Temp dirs in /tmp — required for --read-only container filesystem.
    # NOTE: /tmp is a 64 MB tmpfs (and it counts against the container memory limit).
    # Fine for static content, but if the app accepts uploads, move client_body_temp_path
    # to /data (use a *.tmp name, e.g. /data/nginx.tmp — the nightly backup skips that mask)
    # — anything larger than 64 MB fails with "No space left on device". /data has no quota,
    # so keep client_max_body_size set: the tmpfs ceiling no longer caps uploads for you.
    # client_max_body_size is unset here, so nginx's 1 MB default applies (413 above that).
    proxy_temp_path       /tmp/proxy_temp;
    client_body_temp_path /tmp/client_temp;
    fastcgi_temp_path     /tmp/fastcgi_temp;
    uwsgi_temp_path       /tmp/uwsgi_temp;
    scgi_temp_path        /tmp/scgi_temp;

    include      /etc/nginx/mime.types;
    default_type application/octet-stream;

    access_log /dev/stdout;

    sendfile on;
    keepalive_timeout 65;

    server {
        listen ${PORT};
        server_name _;
        root /usr/share/nginx/html;
        index index.html;

        location /healthz {
            access_log off;
            return 200 'ok\n';
            add_header Content-Type text/plain;
        }

        # Ассет сборки: в имени обязан быть дефис, а в части имени после дефиса —
        # хотя бы одна заглавная буква (index-BAwtAZkw.js). Минимума длины правило
        # не требует, и заглавная ДО дефиса не считается: theme-Dark.css попадает,
        # Theme-dark.css — нет. Точки между хэшем и расширением быть не должно:
        # index-AbC.min.js не попадёт, .min разрывает суффикс.
        # Префикса /assets/ мало: под него попадают и
        # стабильные styles.css с report.pdf, которые залипли бы на год при
        # неизменном имени.
        # ~ , а НЕ ~* : location ~* матчит без учёта регистра, и тогда требование
        # заглавной перестаёт что-либо значить — под правило попадёт и theme-dark.css.
        location ~ "^/assets/[^/]*-[A-Za-z0-9_-]*[A-Z][A-Za-z0-9_-]*\.(js|mjs|css|woff2?)$" {
            # Без always: с ним заголовок уходит и на 404, и тогда ответ «такого бандла
            # нет» кэшируется на сутки. Без always nginx ставит его только на успешные
            # (200/204/301/302/304).
            # На боевом контуре это 404 всё равно не спасает: платформенный middleware
            # Traefik (sandbox-asset-cache) дописывает тот же public, max-age=86400 ПОСЛЕ
            # nginx и на ЛЮБОЙ ответ роутера, 404 включительно — условия по статусу в
            # Traefik нет, и именно поэтому платформенный срок сутки, а не год. Разница
            # видна только там, где Traefik перед контейнером нет: локальный запуск
            # образа. always добавлять всё равно незачем — локальный случай он ухудшит,
            # боевой не изменит.
            add_header Cache-Control "public, max-age=86400";
            try_files $uri =404;
        }

        # Пользовательские загрузки — вырез ИЗ правила картинок ниже, и обязательно с ^~.
        # Regexp картинок матчит любой путь с таким расширением, /uploads/<uuid>.png в том
        # числе; обычный префиксный location /uploads/ этому regexp'у ПРОИГРАЕТ (nginx берёт
        # regex, если префикс не помечен ^~), и загрузки уехали бы в общие кэши с public.
        # Вырез — не предпочтение, а правило docs/contracts/static-caching.md: ни платформа,
        # ни шаблон не знают, приватна ли загрузка, а public разрешает хранить копию общим
        # кэшам, а не только браузеру владельца файла. Поэтому здесь private + ревалидация
        # всегда, независимо от того, что стоит на остальной статике.
        location ^~ /uploads/ {
            add_header Cache-Control "private, no-cache";
            try_files $uri =404;
        }

        # Картинки и шрифты: неделя. Это статика, которую видно всем, кто открыл страницу,
        # и повторный заход за ней не должен стоить ни запроса, ни квоты 0,5 CPU: без
        # max-age браузер шлёт условный запрос на каждый файл — около 344 за сессию по
        # замеру парка. Проект, у которого картинки видны только авторизованным, обязан
        # перекрыть этот дефолт сам — поставить здесь private, no-cache
        # (см. docs/contracts/static-caching.md).
        location ~* \.(png|jpe?g|webp|avif|gif|bmp|svg|ico|woff2?|ttf|otf|eot)$ {
            add_header Cache-Control "public, max-age=604800";
            try_files $uri =404;
        }

        # Без Cache-Control браузер назначает HTML эвристическую свежесть по Last-Modified
        # и какое-то время отдаёт его вообще без запроса — после деплоя клиент держал бы
        # старый документ со ссылками на ассеты, которых в новом контейнере уже нет.
        # no-cache разрешает хранить копию, но обязывает переспросить.
        location / {
            add_header Cache-Control "no-cache";
            try_files $uri $uri/ =404;
        }
    }
}
