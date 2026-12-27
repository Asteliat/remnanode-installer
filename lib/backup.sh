#!/bin/bash
# Список, проверка и восстановление используют один формат и одни пути.
set -euo pipefail
umask 077
if [ "${RW_LOCK_HELD:-0}" != 1 ]; then exec 9>/run/lock/remnanode-ops.lock; fi
flock -n 9 || { echo "Другая операция уже выполняется" >&2; exit 1; }
exec python3 -I - "$@" <<'ARCHIVE_PY'
from datetime import datetime
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path("/")
DIR = ROOT / "var/backups/remnanode"
STATE, NODE, SITE = "etc/remnawave-setup/", "opt/remnanode/", "opt/selfsteal/"
ANSWERS = STATE + "answers.env"
CONFIG = STATE + "configs/"
BASE = {ANSWERS, NODE + ".env", NODE + "docker-compose.yml"}
CADDY = {SITE + n for n in (".env", "docker-compose.yml", "Caddyfile")}
ENV = {ANSWERS, STATE + "net.env", STATE + "alerts.env"}
# Метки владения на другом сервере не дают права удалять его правила.
LOCAL = {STATE + n for n in ("net.owned", "ufw-hy2.port", "managed.sha256", "tuning.previous", "tuning.conf")}
FILES = BASE | CADDY | ENV | LOCAL
TREES = (CONFIG, STATE + "dns-backup/", SITE + "html/", SITE + "ssl/", NODE + "cert/")
PROFILE = {"xhttp": "xhttp", "mixed": "hysteria2", "hy2": "hy2", "grpc": "grpc", "tcp": "tcp"}
KEYS = set("""SCHEMA VERSION PROFILE CERT_SOURCE CERT_DIR PANEL_IP PANEL_PORT NODE_PORT SECRET_KEY CONNECT_PORT
HYSTERIA USE_SELFSTEAL DOMAIN SELFSTEAL_PORT TEMPLATE DUAL_IP IP1 IP2 USE_DNS AUTO_UPDATE SWAP_SIZE
ALERTS TG_TOKEN TG_CHAT MODE IFACE GW BIND_IP GRPC_PORT TCP_PORT XHTTP_PORT NODE_IMAGE CADDY_IMAGE
TUNING TUNE_VPS TUNE_SYSTEM DNS_PROVIDER USE_UFW""".split())
META = "rw-manifest.json"
LIMIT = 256 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise ValueError(message)


def archives():
    return sorted((p for p in DIR.glob("*.tar.gz") if not p.is_symlink() and p.is_file()
                   and re.fullmatch(r"remna(?:wave|node)-[\w.-]+\.tar\.gz", p.name)),
                  key=lambda p: p.stat().st_mtime_ns, reverse=True)


def safe(name):
    parts = name.split("/")
    require(all(p not in ("", ".", "..") and "\\" not in p and ":" not in p
                and p.isprintable() for p in parts), "Недопустимый путь")
    dest = ROOT / name
    require(not any(p.is_symlink() for p in [dest, *dest.parents]), "Символическая ссылка в пути")
    return dest


def parse_env(path):
    values = {}
    for line in path.read_text().splitlines():
        if line.startswith("#") or not line:
            continue
        key, sep, value = line.partition("=")
        require(key in KEYS and sep and key not in values and
                re.fullmatch(r"'[^']*'|[a-zA-Z0-9._:/@+=,-]*", value), "Небезопасный формат " + path.name)
        values[key] = value.strip("'")
    return values


def digest(path):
    with path.open("rb") as f:
        h = hashlib.sha256()
        for block in iter(lambda: f.read(65536), b""):
            h.update(block)
        return h.hexdigest()


def verify(archive, stage):
    # Полное чтение gzip проверяет CRC и хвост до первой записи в рабочий каталог.
    files, seen = {}, set()
    with tempfile.TemporaryFile() as raw:
        with gzip.open(archive, "rb") as source:
            for chunk in iter(lambda: source.read(65536), b""):
                require(raw.tell() + len(chunk) <= LIMIT, "Архив превышает 256 МиБ")
                raw.write(chunk)
        raw.seek(0)
        with tarfile.open(fileobj=raw, mode="r:") as tar:
            for m in tar:
                name = m.name
                safe(name)
                require(name not in seen and len(seen) < 10000, "Повтор или слишком много файлов")
                seen.add(name)
                if m.isdir() and (name.startswith(TREES) or any(
                        n.startswith(name + "/") for n in (*FILES, *TREES))):
                    continue
                require(m.isreg() and not m.issparse() and 0 <= m.size <= LIMIT
                        and (name == META or name in FILES or name.startswith(TREES)),
                        "Посторонний файл, ссылка или специальный объект")
                dest = stage / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(m) as source, dest.open("xb") as target:
                    shutil.copyfileobj(source, target)
                files[name] = digest(dest)
    require(BASE <= files.keys(), "Нет answers.env, .env ноды или Compose")
    for name in ENV & files.keys():
        parse_env(stage / name)
    conf = parse_env(stage / ANSWERS)
    required = set(BASE)
    if META in files:
        files.pop(META)
        meta = json.loads((stage / META).read_text())
        require(meta["schema"] == 2 and files == meta["sha256"], "Неверная сумма или версия копии")
    else:
        require("SCHEMA" not in conf, "Нет манифеста версии 2")
        print("Копия 1.3.5 без контрольных сумм. Проверьте ключи, содержимое сайта и сертификаты.")
    if conf.get("PROFILE") or conf.get("SCHEMA"):
        name = CONFIG + PROFILE[conf["PROFILE"]] + ".json"
        required.add(name)
        require(name in files and json.loads((stage / name).read_text())["inbounds"], "Нет входов профиля")
        required.update({CONFIG + "meta.env", CONFIG + ".active"})
        marker = json.loads((stage / CONFIG / ".active").read_text())
        require(marker["mode"] == conf["PROFILE"] and marker["sha256"] == files[name],
                "Профиль расходится с метаданными")
        if conf["PROFILE"] in ("hy2", "mixed"):
            required.update({NODE + "cert/fullchain.crt", NODE + "cert/private.key"})
        if conf.get("USE_SELFSTEAL") == "yes":
            required.update(CADDY | {SITE + "html/index.html"})
    elif CONFIG + "meta.env" not in files:
        print("В архиве отсутствуют метаданные ключей. Не создавайте новые до сверки с панелью.", file=sys.stderr)
    for name in sorted(required):
        require(name in files and (stage / name).stat().st_size, "Нет обязательного файла " + name)
    return files


def inspect(*args):
    try:
        return subprocess.check_output(args, timeout=5, stderr=subprocess.DEVNULL, text=True).strip()
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def create():
    names = {name for name in FILES if safe(name).is_file()}
    dns_links = {}
    for tree in TREES:
        for path in safe(tree[:-1]).rglob("*"):
            if path.is_symlink() and tree == STATE + "dns-backup/":
                # Храним цель ссылки только как сведения для ручного восстановления.
                dns_links[path.name] = os.readlink(path)
                continue
            name = path.relative_to(ROOT).as_posix()
            if safe(name).is_file():
                names.add(name)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    meta = {"schema": 2, "created": stamp, "dns_links": dns_links, "sha256": {n: digest(ROOT / n) for n in names},
            "images": {n: inspect("docker", "inspect", "-f", "{{.Image}}", n)
                       for n in ("remnanode", "selfsteal")},
            "timers": {n: inspect("systemctl", "is-enabled", "rw-" + n + ".timer")
                       for n in ("node-update", "backup", "healthcheck", "cert-sync")}}
    with tempfile.TemporaryDirectory(dir=DIR) as tmp:
        pending = Path(tmp) / "pending"
        with tarfile.open(pending, "w:gz") as tar:
            for name in sorted(names):
                tar.add(ROOT / name, name, recursive=False)
            entry = tarfile.TarInfo(META)
            data = json.dumps(meta, sort_keys=True).encode()
            entry.size = len(data)
            tar.addfile(entry, io.BytesIO(data))
        verify(pending, Path(tmp) / "check")
        path = DIR / ("remnawave-" + stamp + ".tar.gz")
        pending.chmod(0o600)
        pending.replace(path)
        for old in archives()[14:]:
            old.unlink()
        print(path)


def publish(source, target):
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as out:
        tmp = Path(out.name)
    try:
        shutil.copyfile(source, tmp)
        tmp.replace(target)
    finally:
        tmp.unlink(missing_ok=True)


def restore(archive, apply):
    with tempfile.TemporaryDirectory() as tmp:
        stage = Path(tmp)
        files = verify(archive, stage)
        changes = []
        for name, checksum in sorted(files.items()):
            dest = safe(name)
            action = "добавить" if not dest.exists() else "заменить" if checksum != digest(dest) else "совпадает"
            if name in LOCAL or name.startswith(STATE + "dns-backup/"):
                action = "только для сверки"
            elif action != "совпадает":
                changes.append(name)
            print(action, name)
        # Исключаем устаревшие входы при возврате на другой режим.
        obsolete = []
        if CONFIG + ".active" in files:
            for filename in set(PROFILE.values()):
                name = CONFIG + filename + ".json"
                if name not in files and safe(name).is_file():
                    print("перенести в предыдущую копию", name)
                    obsolete.append(name)
        changes.extend(obsolete)
        # A digest from a different host cannot describe this machine. Rebuild
        # the local integrity check from the already verified file.
        if NODE + ".env" in changes:
            marker = STATE + "managed.sha256"
            target = stage / marker
            target.write_bytes(f"{files[NODE + '.env']}  {ROOT / NODE / '.env'}\n".encode())
            changes.append(marker)
            print("пересчитать локально", marker)
        print("Проверено", datetime.now().isoformat(timespec="seconds"))
        print("Используйте только доверенную копию. Сеть, снимок DNS, таймеры, образы и панель сверяются отдельно.")
        if not apply or not changes:
            return
        saved = Path(tempfile.mkdtemp(prefix="before-restore-", dir=DIR))
        for name in changes:
            if safe(name).exists():
                (saved / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / name, saved / name)
        print("Прежние файлы сохранены в", saved)
        done = []
        try:
            for name in changes:
                done.append(name)
                if name in obsolete:
                    safe(name).unlink()
                else:
                    publish(stage / name, safe(name))
        except BaseException:
            for name in reversed(done):
                if (saved / name).exists():
                    publish(saved / name, safe(name))
                else:
                    safe(name).unlink(missing_ok=True)
            raise
        print("Файлы восстановлены. Проверьте Compose, сертификаты и перезапустите службы.")


def main(args):
    command = args[0] if args else "create"
    if command == "list" and len(args) == 1:
        for path in archives():
            print(path)
    elif command == "create" and len(args) <= 1:
        DIR.mkdir(exist_ok=True, parents=True, mode=0o700)
        DIR.chmod(0o700)
        create()
    elif (command in ("verify", "restore") and len(args) == 2) or (
            command == "restore" and args[2:] == ["--dry-run"]):
        apply = command == "restore" and len(args) == 2
        if apply:
            DIR.mkdir(exist_ok=True, parents=True, mode=0o700)
        restore(Path(args[1]), apply)
    else:
        print("rw-backup.sh create | list | verify FILE | restore FILE [--dry-run]")
        sys.exit(0 if command in ("-h", "--help") else 2)


signal.signal(signal.SIGTERM, signal.default_int_handler)
try:
    main(sys.argv[1:])
except (Exception, KeyboardInterrupt) as exc:
    reason = str(exc) if type(exc) is ValueError else type(exc).__name__
    sys.exit("Ошибка резервной копии. " + reason)
ARCHIVE_PY
