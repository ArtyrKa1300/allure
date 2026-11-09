"""Create local-only credentials and a self-signed certificate, without printing secrets."""

from pathlib import Path
import os
import secrets
import subprocess


ROOT = Path(__file__).resolve().parent
ENV = ROOT.parent / ".env"
DATA = ROOT / "data"


def main():
    os.umask(0o077)
    if ENV.exists():
        raise SystemExit("Local .env already exists; initialization stopped to preserve credentials.")
    DATA.mkdir(exist_ok=True)
    tls = DATA / "tls"
    tls.mkdir(exist_ok=True)
    if any(tls.iterdir()) or (DATA / "htpasswd").exists():
        raise SystemExit("Existing TLS/auth files found; initialization stopped to preserve them.")
    password = secrets.token_urlsafe(32)
    hashed = subprocess.run(
        ["openssl", "passwd", "-6", "-stdin"], input=password + "\n",
        text=True, capture_output=True, check=True,
    ).stdout.strip()
    (DATA / "htpasswd").write_text("allure:" + hashed + "\n")
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-noenc", "-days", "30",
        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
        "-keyout", str(tls / "key.pem"), "-out", str(tls / "cert.pem"),
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    # Nginx workers must read the password hashes; private key remains mode 600.
    DATA.chmod(0o755)
    tls.chmod(0o755)
    (DATA / "htpasswd").chmod(0o644)
    (tls / "cert.pem").chmod(0o644)
    with ENV.open("x") as target:
        target.write(
            "# Local Allure evaluation only. Do not copy to sandbox deployment secrets.\n"
            "ALLURE_ORIGIN=https://localhost:8443\n"
            "ALLURE_HTTPS_PORT=8443\n"
            "ALLURE_BASIC_AUTH_USER=allure\n"
            "ALLURE_BASIC_AUTH_PASSWORD=" + password + "\n"
        )
    print("Local credentials and TLS certificate created. Open the worktree .env in your editor to log in.")


if __name__ == "__main__":
    main()
