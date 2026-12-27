#!/bin/bash
# Профили Remnawave. В answers.env без PROFILE сохранён набор 1.3.5.
set -euo pipefail
umask 077
STATE_DIR="${RW_STATE_DIR:-/etc/remnawave-setup}"
ANSWERS="$STATE_DIR/answers.env"
APL_TARGET="www.apple.com:443"

load_conf() {
    # Не исполняем answers.env. Не передаём генератору SECRET_KEY или токен.
    local key="" value="" seen=" "
    CONNECT_PORT=""; PROFILE=""; HYSTERIA=no; USE_SELFSTEAL=yes
    DOMAIN=""; SELFSTEAL_PORT=9443; XHTTP_PORT=""; GRPC_PORT=""; TCP_PORT=""
    if [ -f "$ANSWERS" ]; then
        while IFS='=' read -r key value || [ -n "$key" ]; do
            case "$key" in
                PROFILE|CONNECT_PORT|HYSTERIA|USE_SELFSTEAL|DOMAIN|SELFSTEAL_PORT|XHTTP_PORT|GRPC_PORT|TCP_PORT) ;;
                *) continue ;;
            esac
            case "$seen" in *" $key "*) echo "Повтор параметра $key" >&2; return 1 ;; esac
            seen+="$key "
            value="${value%$'\r'}"
            case "$value" in
                \'*\'|\"*\") value="${value:1:-1}" ;;
            esac
            if [ "$key" = PROFILE ] && [ -z "$value" ]; then
                echo "Не указан режим PROFILE" >&2; return 1
            fi
            printf -v "$key" '%s' "$value"
        done < "$ANSWERS"
    fi
    CONNECT_PORT="${CONNECT_PORT:-${XHTTP_PORT:-${GRPC_PORT:-${TCP_PORT:-443}}}}"
    if [ "${1:-}" = check ]; then
        PROFILE="${RW_PLAN_PROFILE-$PROFILE}"
        CONNECT_PORT="${RW_PLAN_CONNECT_PORT-$CONNECT_PORT}"
        DOMAIN="${RW_PLAN_DOMAIN-$DOMAIN}"
        HYSTERIA="${RW_PLAN_HYSTERIA-$HYSTERIA}"
        SELFSTEAL_PORT="${RW_PLAN_SELFSTEAL_PORT-$SELFSTEAL_PORT}"
        USE_SELFSTEAL="${RW_PLAN_USE_SELFSTEAL-$USE_SELFSTEAL}"
    fi
    if [ "$USE_SELFSTEAL" = yes ] && [ -n "$DOMAIN" ]; then
        REALITY_TARGET="127.0.0.1:$SELFSTEAL_PORT"
        SNI="$DOMAIN"
    else
        REALITY_TARGET="$APL_TARGET"
        SNI="www.apple.com"
    fi
}

case "${1:-brief}" in
    help|-h|--help)
        cat <<'HELP'
rw-configs.sh check [--from ФАЙЛ]             проверка до записи
rw-configs.sh generate [--test] [--from ФАЙЛ] подготовка профиля
rw-configs.sh generate --force [--test]       явная смена ключей, тегов и shortIds
rw-configs.sh brief                           сводка без ключей
rw-configs.sh show [selected|ТИП|all]         JSON с секретами, только локально
rw-configs.sh path [selected|ТИП]             путь к файлу
rw-configs.sh keys                            publicKey, shortIds и теги
rw-configs.sh test [selected|ТИП|all]         проверка через Xray в контейнере
ТИП — xhttp, mixed (hysteria2), hy2, grpc или tcp.
--from выбирает доверенный экспорт Config Profile. --test требует работающую ноду.
HELP
        exit 0 ;;
    check) ;;
    *) [ -s "$ANSWERS" ] || { echo "Не найден answers.env" >&2; exit 1; } ;;
esac
load_conf "${1:-brief}"
unset SECRET_KEY TG_TOKEN
export PROFILE CONNECT_PORT DOMAIN HYSTERIA USE_SELFSTEAL SELFSTEAL_PORT REALITY_TARGET SNI

# Единый разбор и запись JSON для профиля 2.0 и старого набора. Приватные
# ключи не попадают в аргументы процессов, сообщения об ошибках и сводку.
exec python3 -I - "$STATE_DIR" "$@" <<'PROFILE_PY'
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile

state = Path(sys.argv[1])
directory = state / "configs"
env = os.environ
mode, domain = env["PROFILE"], env["DOMAIN"]
networks = {"xhttp": ("xhttp",), "mixed": ("hy2", "xhttp"),
            "hy2": ("hy2",), "grpc": ("grpc",), "tcp": ("tcp",)}
files = {name: ("hysteria2" if name == "mixed" else name) + ".json" for name in networks}
known = set(files.values()) | {"meta.env", ".active"}
source_hint = "Укажите проверенный экспорт назначенного профиля через --from ФАЙЛ."
target = env["REALITY_TARGET"]
names = [env["SNI"]] if env["USE_SELFSTEAL"] == "yes" and domain else ["www.apple.com", "apple.com"]
cert = {"keyFile": "/etc/remnanode/cert/private.key",
        "certificateFile": "/etc/remnanode/cert/fullchain.crt"}


def require(ok, message="Некорректный профиль или файл состояния."):
    if not ok:
        raise SystemExit("ОШИБКА: " + message)


def valid_port(value):
    return re.fullmatch(r"[1-9][0-9]{0,4}", value) and int(value) <= 65535


def settings():
    require(not mode or mode in networks, "Недопустимый PROFILE.")
    require(valid_port(env["CONNECT_PORT"]) and valid_port(env["SELFSTEAL_PORT"]), "Проверьте порты.")
    require(env["HYSTERIA"] in ("yes", "no") and env["USE_SELFSTEAL"] in ("yes", "no"))
    if mode:
        require((mode in ("mixed", "hy2")) == (env["HYSTERIA"] == "yes"),
                "HYSTERIA должна соответствовать PROFILE.")
    if env["HYSTERIA"] == "yes" or (mode and env["USE_SELFSTEAL"] == "yes"):
        require(domain, "Укажите DOMAIN для TLS или Selfsteal.")
    if domain:
        require(len(domain) <= 253 and all(re.fullmatch(
            r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
            for label in domain.split(".")), "Проверьте DOMAIN.")
    return int(env["CONNECT_PORT"])


def encode(data):
    return (json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + "\n").encode()


def unique_object(items):
    result = dict(items)
    require(len(result) == len(items), "Повтор поля JSON.")
    return result


def decode(raw):
    return json.loads(raw, object_pairs_hook=unique_object)


def read(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 16 * 1024 * 1024,
            "Нужен обычный файл профиля размером до 16 МиБ.")
    return path.read_bytes()


def openssl(*args, data=b""):
    proc = subprocess.run(["openssl", *args], input=data, capture_output=True, timeout=15)
    require(not proc.returncode, "Не удалось получить ключ REALITY через OpenSSL.")
    return proc.stdout


def b64(data):
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def public_key(private):
    # PKCS#8 X25519. Передаём ключ исключительно через stdin.
    der = bytes.fromhex("302e020100300506032b656e04220420") + base64.urlsafe_b64decode(private + "=")
    return b64(openssl("pkey", "-inform", "DER", "-pubout", "-outform", "DER", data=der)[-32:])


def reality_identity():
    private = openssl("genpkey", "-algorithm", "X25519", "-outform", "DER")
    require(len(private) == 48, "Некорректный ответ OpenSSL.")
    return {"privateKey": b64(private[-32:]), "shortIds": [secrets.token_hex(8) for _ in range(6)]}


def new_tag(used):
    while True:
        value = f"Node{secrets.randbelow(10000):04d}"
        if value not in used:
            used.add(value)
            return value


def new_config():
    return {
        "log": {"loglevel": "warning", "access": "none", "dnsLog": False, "maskAddress": "full"},
        "inbounds": [],
        "outbounds": [{"tag": "DIRECT", "protocol": "freedom"},
                      {"tag": "BLOCK", "protocol": "blackhole"}],
        "routing": {"rules": [
            {"ip": ["geoip:private"], "outboundTag": "BLOCK"},
            {"domain": ["geosite:private"], "outboundTag": "BLOCK"},
            {"protocol": ["bittorrent"], "outboundTag": "BLOCK"}]}
    }


def new_inbound(kind, used):
    inbound = {"tag": new_tag(used), "port": port, "listen": "0.0.0.0",
               "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]}}
    if kind == "hy2":
        inbound["sniffing"].update(routeOnly=True, metadataOnly=False, destOverride=[])
        inbound.update(protocol="hysteria", settings={"clients": [], "version": 2},
                       streamSettings={"network": "hysteria", "security": "tls",
                                       "tlsSettings": {"alpn": ["h3"], "serverName": domain,
                                                       "certificates": [cert]},
                                       "hysteriaSettings": {"version": 2, "udpIdleTimeout": 60}})
    else:
        stream = {"network": ("raw" if mode and kind == "tcp" else kind), "security": "reality",
                  "realitySettings": {"show": False, "xver": 0, "target": target,
                                      "serverNames": names, **reality_identity()}}
        if kind == "xhttp":
            stream["xhttpSettings"] = {"mode": "auto", "path": "/"}
        if kind == "grpc":
            stream["grpcSettings"] = {"serviceName": "srv" + secrets.token_hex(4)}
        inbound.update(protocol="vless", settings={"clients": [], "decryption": "none"},
                       streamSettings=stream)
    return inbound


def kind_of(inbound):
    stream = inbound["streamSettings"]
    network = stream["network"]
    require(isinstance(inbound["tag"], str) and
            re.fullmatch(r"[\w.@: +\-]{1,128}", inbound["tag"]), "Недопустимый тег входа.")
    require(type(inbound["port"]) is int and valid_port(str(inbound["port"])))
    if network == "hysteria":
        tls = stream["tlsSettings"]
        require(inbound["protocol"] == "hysteria" and stream["security"] == "tls"
                and inbound["settings"]["version"] == 2 and stream["hysteriaSettings"]["version"] == 2
                and any(all(pair.get(k) == v for k, v in cert.items()) for pair in tls["certificates"]),
                "Проверьте версию HY2 и пути сертификата.")
        return "hy2"
    require(network in ("xhttp", "grpc", "tcp", "raw") and inbound["protocol"] == "vless"
            and stream["security"] == "reality", "Неизвестный вход. Миграция остановлена.")
    reality = stream["realitySettings"]
    ids = reality["shortIds"]
    require(re.fullmatch(r"[A-Za-z0-9_-]{43}", reality["privateKey"]) and
            isinstance(ids, list) and ids and all(re.fullmatch(r"(?:[a-fA-F0-9]{2}){0,8}", s) for s in ids),
            "Проверьте ключ и shortIds.")
    require(isinstance(reality["serverNames"], list) and reality["serverNames"] and reality["target"])
    if network == "xhttp":
        require(isinstance(stream["xhttpSettings"]["path"], str) and stream["xhttpSettings"]["path"])
    if network == "grpc":
        require(stream["grpcSettings"]["serviceName"])
    return "tcp" if network == "raw" else network


def inspect_config(cfg, expected=None):
    require(isinstance(cfg["inbounds"], list) and isinstance(cfg["outbounds"], list) and cfg["outbounds"])
    items = {kind_of(item): item for item in cfg["inbounds"]}
    require(len(items) == len(cfg["inbounds"]) == len({item["tag"] for item in items.values()}),
            "Неоднозначные входы или повтор тегов.")
    allowed = [networks[expected]] if expected else networks.values()
    require(any(set(items) == set(group) for group in allowed), "Состав входов не соответствует профилю.")
    return items


def endpoint(item, kind, importing):
    stream = item["streamSettings"]
    if importing:
        require(item["port"] == port, "Порт экспорта расходится с CONNECT_PORT.")
    item["port"] = port
    if kind == "hy2":
        tls = stream["tlsSettings"]
        require(not importing or tls["serverName"] == domain, "Домен HY2 в экспорте расходится с DOMAIN.")
        tls["serverName"] = domain
    else:
        reality = stream["realitySettings"]
        require(not importing or (reality["target"] == target and names[0] in reality["serverNames"]),
                "Сверьте target, SNI и настройки Selfsteal с экспортом.")
        # Оставляем дополнительные имена при неизменном целевом домене.
        if names[0] not in reality["serverNames"]:
            reality["serverNames"] = names
        reality["target"] = target


def metadata(name, items):
    prefix = files[name].split(".")[0].upper()
    result = ""
    for kind in networks[name]:
        item = items[kind]
        field = prefix + ("_XHTTP" if name == "mixed" and kind == "xhttp" else "")
        result += f"{field}_TAG='{item['tag']}'\n"
        if kind != "hy2":
            reality = item["streamSettings"]["realitySettings"]
            result += f"{field}_PUB='{public_key(reality['privateKey'])}'\n"
            result += f"{field}_SIDS='{','.join(reality['shortIds'])}'\n"
    return result.encode()


def current(previous):
    marker = decode(previous[".active"])
    active = marker["mode"]
    require(marker["version"] == 2 and active in files)
    require(set(previous) == {files[active], "meta.env", ".active"}, source_hint)
    raw = previous[files[active]]
    require(hashlib.sha256(raw).hexdigest() == marker["sha256"],
            "Локальный профиль изменился. " + source_hint)
    cfg = decode(raw)
    inspect_config(cfg, active)
    return cfg, marker


def selected(previous, source):
    parked = {}
    imported = None
    if source:
        raw = read(source)
        imported = hashlib.sha256(raw).hexdigest()
        cfg = decode(raw)
        items = inspect_config(cfg)
        require(set(items).intersection(networks[mode]), "В экспорте нет входов выбранного режима.")
        # При повторном импорте того же файла сохраняем добавленный ранее вход.
        # Не переносим входы между разными источниками.
        if ".active" in previous:
            prior = decode(previous[".active"])
            if prior.get("source") == imported:
                existing, marker = current(previous)
                active = inspect_config(existing, marker["mode"])
                active.update(marker["parked"])
                parked = {k: v for k, v in active.items() if k not in items}
    elif previous:
        require(".active" in previous, "Неизвестно, какой профиль назначен в панели. " + source_hint)
        cfg, marker = current(previous)
        parked = marker["parked"]
        imported = None if force else marker.get("source")
        items = inspect_config(cfg)
    else:
        require(not (directory / "history").exists(), "Рабочие файлы отсутствуют. " + source_hint)
        cfg, items = new_config(), {}
    for kind, item in parked.items():
        require(kind not in items and kind_of(item) == kind)
    items.update(parked)
    used = {item["tag"] for item in items.values()}
    require(len(used) == len(items), "Теги активных и сохранённых входов совпадают.")
    kept = {}
    for kind in networks[mode]:
        if kind in items:
            item = items.pop(kind)
            endpoint(item, kind, bool(source))
            if force:
                old_tag, item["tag"] = item["tag"], new_tag(used)
                for rule in cfg.get("routing", {}).get("rules", []):
                    if "inboundTag" in rule:
                        require(isinstance(rule["inboundTag"], list))
                        rule["inboundTag"] = [item["tag"] if t == old_tag else t for t in rule["inboundTag"]]
                if kind != "hy2":
                    item["streamSettings"]["realitySettings"].update(reality_identity())
            kept[kind] = item
        elif not checking:
            kept[kind] = new_inbound(kind, used)
    if checking:
        return {}
    # Сохраняем исходный порядок при импорте, добавляем только новые входы.
    ordered = [kind_of(i) for i in cfg["inbounds"] if kind_of(i) in kept]
    ordered += [kind for kind in kept if kind not in ordered]
    cfg["inbounds"] = [kept[kind] for kind in ordered]
    inspect_config(cfg, mode)
    raw = encode(cfg)
    marker = {"version": 2, "mode": mode, "sha256": hashlib.sha256(raw).hexdigest(),
              "source": imported, "parked": items}
    return {files[mode]: raw, "meta.env": metadata(mode, kept), ".active": encode(marker)}


def legacy(previous):
    require(".active" not in previous and files["hy2"] not in previous, "Восстановите PROFILE в answers.env.")
    result = {"meta.env": b""}
    configs = {k: decode(previous[v]) for k, v in files.items() if v in previous}
    used = {item["tag"] for k, cfg in configs.items() for item in inspect_config(cfg, k).values()}
    for name in wanted:
        cfg = configs.get(name, new_config())
        if cfg["inbounds"] and not force:
            for kind, item in inspect_config(cfg, name).items():
                endpoint(item, kind, False)
        elif not checking:
            cfg["inbounds"] = [new_inbound(kind, used) for kind in networks[name]]
        if not checking:
            result[files[name]] = encode(cfg)
            result["meta.env"] += metadata(name, inspect_config(cfg, name))
    return result


def test_xray(raw):
    # Отдельный временный файл с правами 0600. Не публикуем ошибки парсера с ключами.
    script = """set -eu
umask 077
dir=$(mktemp -d /tmp/rw-profile.XXXXXXXX)
file="$dir/profile.json"
trap 'rm -f "$file"; rmdir "$dir"' EXIT
cat > "$file"
binary=$(command -v xray || true)
"${binary:-/usr/local/bin/xray}" run -test -c "$file"
"""
    proc = subprocess.run(["docker", "exec", "-i", "remnanode", "sh", "-c", script],
                          input=raw, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=40)
    require(not proc.returncode, "Xray не подтвердил профиль. Проверьте ноду, JSON и файлы TLS.")


def publish(previous, result):
    if previous == result:
        print("Профиль без изменений.")
        return
    history = directory / "history"
    require(not history.is_symlink())
    if previous:
        history.mkdir(mode=0o700, exist_ok=True)
        backup = Path(tempfile.mkdtemp(prefix="before-", dir=history))
        for filename, raw in previous.items():
            (backup / filename).write_bytes(raw)
            require(read(backup / filename) == raw, "Не удалось проверить резервную копию.")
        print("Предыдущие файлы сохранены в", backup)
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        stage = Path(tmp)
        for filename, raw in result.items():
            (stage / filename).write_bytes(raw)
        changed = []
        try:
            # Маркер устанавливаем последним. Несоответствие файлов маркеру
            # после внезапного отключения питания блокирует повторную запись.
            for filename in sorted(set(previous) | set(result), key=lambda k: k == ".active"):
                dst = directory / filename
                if filename in result:
                    os.replace(stage / filename, dst)
                else:
                    dst.unlink()
                changed.append(filename)
        except BaseException:
            for filename in reversed(changed):
                dst = directory / filename
                if filename in previous:
                    (stage / filename).write_bytes(previous[filename])
                    os.replace(stage / filename, dst)
                else:
                    dst.unlink()
            raise
    print("Сохранено в", directory / files[mode] if mode else directory)


def report(previous, args):
    require(len(args) <= 1)
    if mode:
        _, marker = current(previous)
        require(marker["mode"] == mode, "Выбранный профиль ещё не создан.")
    requested = args[0] if args else ("xhttp" if cmd == "path" and not mode else "all")
    if requested == "selected":
        require(mode, "В answers.env 1.3.5 не выбран профиль.")
        requested = mode
    if requested in ("hysteria2", "hysteria") or (requested == "hy2" and mode != "hy2"):
        requested = "mixed"
    choices = wanted if requested == "all" else [requested]
    require(all(name in wanted for name in choices), "Нет такого профиля в выбранном режиме.")
    for name in choices:
        filename = files[name]
        require(filename in previous, "Файл профиля не найден. Проверьте конфигурацию.")
        raw = previous[filename]
        items = inspect_config(decode(raw), name)
        if cmd == "path":
            print(directory / filename)
        elif cmd == "show":
            if len(choices) > 1:
                print(f"=== {name} ===")
            print(raw.decode().rstrip())
        elif cmd == "test":
            test_xray(raw)
            print("Xray принял", name)
        else:
            print(f"{name} — {directory / filename}")
            for kind, item in items.items():
                proto = "UDP" if kind == "hy2" else "TCP"
                print(f"  {kind}  {proto}/{item['port']}  tag {item['tag']}")
                if cmd == "keys" and kind != "hy2":
                    reality = item["streamSettings"]["realitySettings"]
                    print("    publicKey:", public_key(reality["privateKey"]))
                    print("    shortIds:", ",".join(reality["shortIds"]))
    if cmd in ("brief", "status", "list") and mode:
        print("Импортируйте JSON в отдельный Config Profile и назначьте его ноде.")
        print("Привяжите Host к каждому нужному входу, включите входы в Squads.")
        print("Проверьте видимость Host в тестовой подписке и HTTPS по каждому протоколу.")
        print("Профиль содержит секреты. Показывайте его только локально командой rw-configs.sh show selected.")


def main(args):
    global mode, port, wanted, cmd, checking, force
    port = settings()
    wanted = [mode] if mode else ["xhttp", "grpc", "tcp"] + (["mixed"] if env["HYSTERIA"] == "yes" else [])
    cmd = args.pop(0) if args else "brief"
    checking = cmd == "check"
    require(not directory.is_symlink() and not state.is_symlink())
    if cmd == "generate":
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        if sys.platform != "win32":
            import fcntl
            # Блокируем каталог до завершения процесса, в том числе при запуске вне меню.
            fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            os.chmod(directory, 0o700)
    previous = {name: read(directory / name) for name in known
                if (directory / name).exists() or (directory / name).is_symlink()}
    if cmd not in ("generate", "check"):
        require(cmd in ("brief", "status", "list", "path", "show", "test", "keys"), "Команда неизвестна. См. --help.")
        report(previous, args)
        return
    source = None
    force = test = False
    while args:
        arg = args.pop(0)
        if arg == "--from" and args and not source and mode:
            source = Path(args.pop(0))
        elif arg == "--force" and not checking:
            force = True
        elif arg == "--test" and not checking:
            test = True
        else:
            require(False, "Проверьте параметры команды. См. --help.")
    require(not (source and force), "Разделите импорт профиля и смену ключей.")
    result = selected(previous, source) if mode else legacy(previous)
    if checking:
        print("Проверка входных данных завершена. Ключи и файлы не изменены.")
        return
    if test:
        for name in wanted:
            test_xray(result[files[name]])
        print("Проверка Xray пройдена.")
    publish(previous, result)


try:
    main(sys.argv[2:])
except BlockingIOError:
    sys.exit("ОШИБКА: генератор уже запущен.")
except (OSError, subprocess.SubprocessError):
    sys.exit("ОШИБКА: проверьте доступ к файлам, OpenSSL и контейнеру при проверке Xray.")
except (KeyError, AttributeError, IndexError, ValueError, TypeError, RecursionError):
    sys.exit("ОШИБКА: проверьте структуру JSON и локальное состояние профиля.")
PROFILE_PY
