"""Run the upstream API and Nginx under the sandbox's single-container contract."""

import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time
from urllib.parse import urlsplit


def settings_from_env(environ):
    origin = environ.get("ALLURE_ORIGIN", "").rstrip("/")
    parsed = urlsplit(origin)
    if (parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password
            or parsed.path or parsed.query or parsed.fragment or any(c.isspace() for c in origin)
            or parsed.port == 0):
        raise ValueError("ALLURE_ORIGIN must be an HTTPS origin without credentials, path, query or fragment")
    username = environ.get("ALLURE_BASIC_AUTH_USER", "")
    password = environ.get("ALLURE_BASIC_AUTH_PASSWORD", "")
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", username):
        raise ValueError("ALLURE_BASIC_AUTH_USER must contain 1-64 letters, digits, dots, underscores or hyphens")
    if not password or any(c in password for c in "\n\r\0"):
        raise ValueError("ALLURE_BASIC_AUTH_PASSWORD must be non-empty and contain no line breaks or nulls")
    port = int(environ.get("PORT", "8080"))
    if not 1024 <= port <= 65535 or port == 5050:
        raise ValueError("PORT must be 1024-65535 and different from the internal API port 5050")
    return {"origin": origin, "port": port, "username": username, "password": password}


def main():
    settings = settings_from_env(os.environ)
    os.umask(0o077)
    runtime = Path("/tmp/allure-sandbox")
    runtime.mkdir(exist_ok=True)
    for directory in ("projects/default/results", "projects/default/reports", "upload.tmp", "java.tmp", "nginx.tmp"):
        (Path("/data") / directory).mkdir(parents=True, exist_ok=True)
    probe = Path("/data/upload.tmp/startup-probe")
    probe.write_text("ok")
    probe.unlink()
    password_hash = subprocess.run(
        ["openssl", "passwd", "-6", "-stdin"], input=settings["password"] + "\n",
        text=True, capture_output=True, check=True,
    ).stdout.strip()
    (runtime / "htpasswd").write_text(settings["username"] + ":" + password_hash + "\n")
    ui_config = {
        "ALLURE_DOCKER_API_URL": settings["origin"] + "/allure-docker-service",
        "ROUTER_BASE_NAME": "/allure-docker-service-ui",
    }
    (runtime / "env-config.js").write_text("window._env_ = " + json.dumps(ui_config) + ";\n")
    version = Path("/opt/allure-docker-service-ui/ui_version").read_text().strip()
    config = {
        "version": version, "prefix": "/allure-docker-service-ui",
        "full_allure_docker_api_url": ui_config["ALLURE_DOCKER_API_URL"],
    }
    (runtime / "config.json").write_text(json.dumps(config))
    (runtime / "ui-config.json").write_text(json.dumps({
        "data": config, "meta_data": {"message": "Config successfully obtained"},
    }))
    template = Path(__file__).with_name("nginx.conf.template").read_text()
    nginx_config = runtime / "nginx.conf"
    nginx_config.write_text(template.replace("@PORT@", str(settings["port"])))

    child_env = {k: v for k, v in os.environ.items() if not k.startswith("ALLURE_BASIC_AUTH_")}
    api_env = child_env | {"PORT": "5050", "TLS": "1", "SECURITY_ENABLED": "0"}
    subprocess.run(["nginx", "-t", "-c", str(nginx_config)], env=child_env, check=True)
    children = []
    stopping = False

    def stop(_signal, _frame):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        children.append(subprocess.Popen(
            [sys.executable, str(Path(__file__).with_name("api.py"))],
            env=api_env, start_new_session=True,
        ))
        children.append(subprocess.Popen(
            ["nginx", "-c", str(nginx_config), "-g", "daemon off;"],
            env=child_env, start_new_session=True,
        ))
        while not stopping:
            if any(child.poll() is not None for child in children):
                print("An Allure child process exited; stopping container", file=sys.stderr)
                return 1
            time.sleep(0.25)
        return 0
    finally:
        for child in children:
            try:
                os.killpg(child.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        for child in children:
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        print("Allure startup failed (" + type(error).__name__ + "); check configuration and /data permissions", file=sys.stderr)
        sys.exit(1)
