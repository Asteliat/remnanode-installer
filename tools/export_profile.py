"""Generate one private server profile on an administrator's computer, offline."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

MODES = {
    "xhttp": "XHTTP REALITY по TCP и локальный Caddy",
    "mixed": "единый профиль XHTTP REALITY и Hysteria2 на TCP и UDP",
    "hy2": "один вход Hysteria2 по UDP с сертификатом ноды",
    "grpc": "gRPC REALITY для совместимости",
    "tcp": "RAW REALITY по TCP для совместимости",
}


def main():
    parser = argparse.ArgumentParser(description="Серверный JSON Remnawave для новой ноды, без установки и подключения к панели.")
    parser.add_argument("mode", choices=MODES, help="режим для нового сервера")
    parser.add_argument("domain", help="ваш домен без https://")
    parser.add_argument("output", type=Path, help="новый приватный JSON вне репозитория")
    parser.add_argument("--port", type=int, default=443)
    parser.add_argument("--caddy-port", type=int, default=9443)
    args = parser.parse_args()
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z]{2,}", args.domain):
        parser.error("Нужен домен без протокола, пути и порта.")
    if not all(0 < n <= 65535 for n in (args.port, args.caddy_port)):
        parser.error("Нужны порты от 1 до 65535.")
    if args.mode != "hy2" and len({80, args.port, args.caddy_port}) != 3:
        parser.error("Caddy, HTTP на порту 80 и внешний вход TCP требуют разных портов.")
    out = args.output.resolve()
    if out.exists() or args.output.is_symlink() or not out.parent.is_dir():
        parser.error("Нужен новый файл в существующем приватном каталоге.")
    root = Path(__file__).resolve().parents[1]
    if (root / ".git").exists() and root in out.parents:
        parser.error("Сохраните профиль вне репозитория, чтобы не опубликовать приватные ключи.")
    bash = os.environ.get("BASH_EXE") or (
        r"C:\Program Files\Git\bin\bash.exe" if os.name == "nt" else shutil.which("bash"))
    if not bash or not shutil.which(bash):
        parser.error("Требуется Bash. В Windows установите Git for Windows.")
    source = (root / "lib/profiles.sh").read_text(encoding="utf-8")
    if os.name == "nt":
        source = source.replace("exec python3 -I - ", "exec python -I -X utf8 - ")
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)
        (path / "profiles.sh").write_bytes(source.encode())
        settings = {"PROFILE": args.mode, "DOMAIN": args.domain,
                    "HYSTERIA": "yes" if args.mode in ("mixed", "hy2") else "no",
                    "CONNECT_PORT": args.port, "SELFSTEAL_PORT": args.caddy_port,
                    "USE_SELFSTEAL": "no" if args.mode == "hy2" else "yes"}
        (path / "answers.env").write_bytes("".join(
            f"{k}='{v}'\n" for k, v in settings.items()).encode())
        proc = subprocess.run([bash, "--noprofile", "--norc", "profiles.sh", "generate"],
                              cwd=path, env=dict(os.environ, RW_STATE_DIR="."), timeout=30,
                              stdout=subprocess.DEVNULL)
        if proc.returncode:
            sys.exit("Проверьте имя домена, Bash и OpenSSL.")
        (profile,) = (path / "configs").glob("*.json")
        payload = profile.read_bytes()
        fd = os.open(out, os.O_CREAT | os.O_WRONLY | os.O_EXCL | getattr(os, "O_BINARY", 0), 0o600)
        with os.fdopen(fd, "wb") as file:
            file.write(payload)
    print(f"{MODES[args.mode]}. Файл создан в {out}.")
    if args.mode in ("mixed", "hy2"):
        print("Для HY2 на ноде нужны fullchain.crt и private.key в /etc/remnanode/cert внутри контейнера.")
    print("JSON относится к Config Profile ноды. Защитите файл и не передавайте его клиентам.")
    print("Перед назначением используйте этот же файл с --profile-from и проверьте Xray на тестовой ноде.")


if __name__ == "__main__":
    main()
