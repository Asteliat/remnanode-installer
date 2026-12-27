"""Локальная проверка обмена через два процесса Xray. Запуск python3 tests/loopback.py /path/to/xray."""
from contextlib import contextmanager, ExitStack, suppress
from http.client import HTTPConnection, HTTPException
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid

LOCAL = "127.0.0.1"
NAME = "loopback.test"
ROOT = Path(__file__).resolve().parents[1]
BASH = os.environ.get("BASH_EXE") or (
    r"C:\Program Files\Git\bin\bash.exe" if os.name == "nt" else shutil.which("bash")
)
OPENSSL = shutil.which("openssl") or r"C:\Program Files\Git\usr\bin\openssl.exe"


def port():
    """Для mixed проверяем доступность одного номера по TCP и UDP."""
    for _ in range(20):
        with socket.socket() as tcp, socket.socket(type=socket.SOCK_DGRAM) as udp:
            tcp.bind((LOCAL, 0))
            number = tcp.getsockname()[1]
            try:
                udp.bind((LOCAL, number))
            except OSError:
                continue
            return number
    raise RuntimeError("Не найден свободный локальный порт")


class Origin(BaseHTTPRequestHandler):
    def handle(self):
        self.request.settimeout(5)
        if isinstance(self.request, ssl.SSLSocket):
            # В этой ветке нужна только локальная TLS-цель. REALITY разрывает
            # пробное TLS-соединение до отправки обычного запроса.
            with suppress(OSError):
                self.request.do_handshake()
                self.request.recv(1)
            return
        super().handle()

    def do_CONNECT(self):
        # Заглушка завершает запрос на этом же сокете. Подключений к цели нет.
        if self.path != f"{LOCAL}:{self.server.server_port}" or getattr(self, "tunnel", False):
            self.send_error(403)
            return
        self.tunnel = True
        self.send_response_only(200)
        self.end_headers()
        self.handle_one_request()

    def do_GET(self):
        if self.path != "/check" or self.client_address[0] != LOCAL or not getattr(self, "tunnel", False):
            self.send_error(403)
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(self.server.token)))
        self.end_headers()
        self.wfile.write(self.server.token)

    def log_message(self, *args):
        pass


@contextmanager
def local_http(tls=False):
    with ThreadingHTTPServer((LOCAL, 0), Origin) as server:
        server.token = b""
        if tls:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.minimum_version = ssl.TLSVersion.TLSv1_3
            ctx.set_alpn_protocols(["h2"])
            ctx.load_cert_chain("chain.pem", "key.pem")
            server.socket = ctx.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join(timeout=3)


def generate(mode, target):
    state = Path(mode)
    state.mkdir()
    hy = "no" if mode == "xhttp" else "yes"
    (state / "answers.env").write_bytes(
        f"PROFILE='{mode}'\nDOMAIN='{NAME}'\nHYSTERIA='{hy}'\nUSE_SELFSTEAL='yes'\n"
        f"CONNECT_PORT='{port()}'\nSELFSTEAL_PORT='{target}'\n".encode())
    subprocess.run([BASH, "--noprofile", "--norc", "generator.sh", "generate"],
                   env={**os.environ, "RW_STATE_DIR": mode}, check=True, timeout=30)
    config, = (state / "configs").glob("*.json")
    meta = (state / "configs" / "meta.env").read_text()
    return json.loads(config.read_bytes()), meta


def client_outbound(inbound, meta, target):
    stream = inbound["streamSettings"]
    peer = {"address": LOCAL, "port": inbound["port"]}
    protocol = inbound["protocol"]
    if protocol == "vless":
        rs = stream["realitySettings"]
        if rs["target"] != f"{LOCAL}:{target}" or rs["serverNames"] != [NAME]:
            raise RuntimeError("Разрешена только локальная цель")
        uid = str(uuid.uuid4())
        inbound["settings"]["clients"] = [{"id": uid}]
        public, = re.findall(r"_PUB='([A-Za-z0-9_-]{43})'", meta)
        settings = {**peer, "id": uid, "encryption": "none"}
        transport = {"network": "xhttp", "security": "reality",
                     "xhttpSettings": stream["xhttpSettings"],
                     "realitySettings": {"fingerprint": "chrome", "serverName": NAME,
                                         "publicKey": public, "shortId": rs["shortIds"][0]}}
    elif protocol == "hysteria":
        auth = secrets.token_urlsafe(24)
        inbound["settings"]["clients"] = [{"auth": auth}]
        cert = str(Path("chain.pem").resolve())
        stream["tlsSettings"]["certificates"] = [
            {"certificateFile": cert, "keyFile": str(Path("key.pem").resolve())}]
        settings = {"version": 2, **peer}
        transport = {"network": "hysteria", "security": "tls",
                     "tlsSettings": {"serverName": NAME, "alpn": ["h3"],
                                     "certificates": [{"certificateFile": cert, "usage": "verify"}]},
                     "hysteriaSettings": {"version": 2, "auth": auth}}
    else:
        raise RuntimeError("Неожиданный протокол")
    return {"protocol": protocol, "settings": settings, "streamSettings": transport}


@contextmanager
def core(binary, role, cfg):
    if not cfg["inbounds"] or any(item.get("listen") != LOCAL for item in cfg["inbounds"]):
        raise RuntimeError("Разрешены только слушатели на 127.0.0.1")
    path = Path(role + ".json")
    path.write_bytes(json.dumps(cfg).encode())
    with Path(role + ".log").open("wb") as log:
        proc = subprocess.Popen([binary, "run", "-c", str(path)], stdin=subprocess.DEVNULL,
                                stdout=log, stderr=log)
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


def exchange(server, client, entry, origin):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if server.poll() is not None or client.poll() is not None:
            raise RuntimeError("Процесс Xray завершился до проверки")
        conn = HTTPConnection(LOCAL, entry, timeout=2)
        try:
            conn.request("GET", "/check")
            reply = conn.getresponse()
            if reply.status == 200 and reply.read() == origin.token:
                return
        except (OSError, HTTPException):
            time.sleep(0.15)
        finally:
            conn.close()
    raise RuntimeError("Не получен контрольный ответ")


def exercise(binary, mode, expected, origin, target):
    server, meta = generate(mode, target)
    if sorted(i["streamSettings"]["network"] for i in server["inbounds"]) != expected:
        raise RuntimeError("Неверный состав профиля")
    if len({item["port"] for item in server["inbounds"]}) != 1:
        raise RuntimeError("Для входов ожидается один номер порта")
    # Только в рабочей копии. Исключение из geoip:private действует исключительно
    # для HTTP-приёмника теста. Все остальные назначения запрещаем.
    server["outbounds"].append({"tag": "TEST", "protocol": "http",
                                "settings": {"address": LOCAL, "port": origin.server_port}})
    server["routing"]["rules"][:0] = [
        {"ip": [LOCAL + "/32"], "port": str(origin.server_port), "network": "tcp", "outboundTag": "TEST"},
        {"network": "tcp,udp", "outboundTag": "BLOCK"}]
    peers = []
    for item in server["inbounds"]:
        item["listen"] = LOCAL
        peers.append(client_outbound(item, meta, target))
    with core(binary, "server", server) as srv:
        for peer in peers:
            network = peer["streamSettings"]["network"]
            print(f"{mode} / {network}", flush=True)
            origin.token = secrets.token_bytes(32)
            entry = port()
            client = {"log": {"loglevel": "warning"},
                      "inbounds": [{"listen": LOCAL, "port": entry, "protocol": "dokodemo-door",
                                    "settings": {"network": "tcp", "address": LOCAL,
                                                 "port": origin.server_port}}],
                      "outbounds": [peer]}
            with core(binary, "client", client) as cli:
                exchange(srv, cli, entry, origin)
            print("Локальная HTTP-проверка пройдена", flush=True)


def main(binary):
    source = (ROOT / "install.sh").read_text(encoding="utf-8")
    generator = source.split("<<'CONFIGS_EOF'\n", 1)[1].split("\nCONFIGS_EOF", 1)[0]
    if os.name == "nt":
        generator = generator.replace("exec python3 -I - ", "exec python -I -X utf8 - ")
    prev = Path.cwd()
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        stack.callback(os.umask, os.umask(0o077))
        stack.callback(os.chdir, prev)
        os.chdir(tmp)
        Path("generator.sh").write_bytes(generator.encode())
        subprocess.run([OPENSSL, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", f"/CN={NAME}", "-addext", f"subjectAltName=DNS:{NAME}",
                        "-keyout", "key.pem", "-out", "chain.pem"],
                       capture_output=True, check=True, timeout=30)
        with local_http() as origin, local_http(tls=True) as target:
            for mode, networks in (("xhttp", ["xhttp"]), ("mixed", ["hysteria", "xhttp"]),
                                   ("hy2", ["hysteria"])):
                exercise(binary, mode, networks, origin, target.server_port)


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve(strict=True))
