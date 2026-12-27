"""Проверки встроенного rw-configs.sh в локальном каталоге, без доступа к Docker или панели."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from validate_generated import validate

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / "install.sh").read_text(encoding="utf-8").split(
    "<<'CONFIGS_EOF'\n", 1)[1].split("\nCONFIGS_EOF", 1)[0]
BASH = os.environ.get("BASH_EXE") or (
    r"C:\Program Files\Git\bin\bash.exe" if os.name == "nt" else shutil.which("bash")
)


class Profiles(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.state = self.root / "state"
        self.state.mkdir()
        self.directory = self.state / "configs"
        self.answers = self.state / "answers.env"
        script = SCRIPT
        if os.name == "nt":
            script = script.replace("exec python3 -I - ", "exec python -I -X utf8 - ")
        # Подменяем только внешний вызов. Читаем переданный через stdin JSON,
        # имитируем сообщение Xray c чувствительным содержимым.
        self.assertIn('["docker", "exec"', script)
        script = script.replace('["docker", "exec"', '[sys.executable, "docker.py", "exec"')
        (self.root / "docker.py").write_text(
            'import json, sys, os\n'
            'assert sys.argv[1:4] == ["exec", "-i", "remnanode"]\n'
            'assert json.load(sys.stdin)["inbounds"]\n'
            'print("SECRET_XRAY_ERROR", file=sys.stderr)\n'
            'sys.exit(int(os.environ.get("MOCK_DOCKER", "0")))\n', encoding="utf-8")
        (self.root / "rw-configs.sh").write_bytes(script.encode())

    def configure(self, mode, domain="node.example.com", port=443, site="yes"):
        flags = {"CONNECT_PORT": port, "HYSTERIA": "yes" if mode in (None, "mixed", "hy2") else "no",
                 "USE_SELFSTEAL": site, "DOMAIN": domain, "SECRET_KEY": "SECRET_NODE_KEY"}
        if mode:
            flags["PROFILE"] = mode
        self.answers.write_bytes("".join(f"{k}='{v}'\n" for k, v in flags.items()).encode())

    def run_cmd(self, *args, fail=False, **env):
        result = subprocess.run(
            [BASH, "--noprofile", "--norc", "rw-configs.sh", *args], cwd=self.root,
            env={**os.environ, "RW_STATE_DIR": "state", **env}, timeout=30,
            capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(bool(result.returncode), fail, result.stderr)
        for marker in ("SECRET_NODE_KEY", "SECRET_XRAY_ERROR"):
            self.assertNotIn(marker, result.stdout + result.stderr)
        return result.stdout + result.stderr if fail else result.stdout

    def snapshot(self):
        return {p.relative_to(self.directory): (p.read_bytes(), p.stat().st_mtime_ns)
                for p in self.directory.rglob("*") if p.is_file()}

    def generate(self, mode):
        self.configure(mode)
        self.run_cmd("generate")
        return json.loads(self.run_cmd("show", "selected"))["inbounds"]

    def test_selected_roundtrip(self):
        cases = {"xhttp": ["xhttp"], "mixed": ["hysteria", "xhttp"], "hy2": ["hysteria"],
                 "grpc": ["grpc"], "tcp": ["raw"]}
        for mode, networks in cases.items():
            with self.subTest(mode=mode):
                self.configure(mode, site="no" if mode == "hy2" else "yes")
                self.run_cmd("check")
                self.assertFalse(self.directory.exists())
                log = self.run_cmd("generate", "--test") + self.run_cmd("brief")
                raw = self.run_cmd("show", "selected")
                cfg = json.loads(raw)
                files = list(self.directory.glob("*.json"))
                self.assertEqual([p.stem for p in files], ["hysteria2" if mode == "mixed" else mode])
                self.assertEqual(self.root / self.run_cmd("path", "selected").strip(), files[0])
                self.assertIn("Squads", log)
                self.assertEqual([i["streamSettings"]["network"] for i in cfg["inbounds"]], networks)
                self.assertEqual(len(cfg["routing"]["rules"]), 3)
                self.assertNotIn("fakedns", cfg)
                self.assertFalse(cfg["log"]["dnsLog"])
                self.assertEqual(cfg["log"]["access"], "none")
                self.assertEqual(cfg["log"]["maskAddress"], "full")
                for item in cfg["inbounds"]:
                    if item["protocol"] == "hysteria":
                        self.assertTrue(item["sniffing"]["routeOnly"])
                        self.assertEqual(item["sniffing"]["destOverride"], [])
                        self.assertEqual(item["streamSettings"]["tlsSettings"]["serverName"], "node.example.com")
                    else:
                        reality = item["streamSettings"]["realitySettings"]
                        self.assertNotIn(reality["privateKey"], log)
                        self.assertNotIn(reality["shortIds"][0], log)
                if os.name != "nt":
                    self.assertEqual(self.directory.stat().st_mode & 0o777, 0o700)
                    for path in self.directory.iterdir():
                        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                before = self.snapshot()
                self.run_cmd("generate")
                self.run_cmd("test", "selected")
                self.assertEqual(self.snapshot(), before)
                self.directory.rename(self.root / mode)

    def test_legacy_and_confirmation(self):
        self.configure(None)
        self.run_cmd("generate")
        shutil.copytree(self.directory, self.root / "before")
        self.run_cmd("generate")
        validate(self.directory, self.root / "before")
        previous = self.snapshot()
        self.configure("xhttp")
        for cmd in ("check", "generate"):
            self.assertIn("--from", self.run_cmd(cmd, fail=True))
        self.assertEqual(self.snapshot(), previous)
        old = json.loads((self.directory / "hysteria2.json").read_bytes())
        exported = old["inbounds"][1]
        exported["streamSettings"]["xhttpSettings"].update(path="/custom", mode="stream-up")
        old["routing"]["rules"].append({"domain": ["example.org"], "outboundTag": "DIRECT"})
        (self.root / "offline.json").write_bytes(json.dumps(old).encode())
        self.run_cmd("check", "--from", "offline.json")
        self.assertEqual(self.snapshot(), previous)
        self.run_cmd("generate", "--from", "offline.json")
        cfg = json.loads(self.run_cmd("show", "selected"))
        self.assertEqual(cfg["inbounds"], [exported])
        self.assertEqual(cfg["routing"], old["routing"])
        self.assertEqual(self.generate("mixed")[0], exported)
        self.assertEqual(self.generate("mixed")[1], old["inbounds"][0])
        self.assertTrue(list((self.directory / "history").glob("*/grpc.json")))

    def test_repeated_import_preserves_added_hy2(self):
        self.generate("xhttp")
        shutil.copyfile(self.directory / "xhttp.json", self.root / "source.json")
        self.configure("mixed")
        self.run_cmd("generate", "--from", "source.json")
        previous = self.snapshot()
        self.run_cmd("generate", "--from", "source.json")
        self.assertEqual(self.snapshot(), previous)
        first = self.run_cmd("show", "selected")
        for mode in ("xhttp", "mixed"):
            self.configure(mode)
            self.run_cmd("generate", "--from", "source.json")
        self.assertEqual(self.run_cmd("show", "selected"), first)

    def test_toggle_only_changes_selected_inbounds(self):
        xhttp, = self.generate("xhttp")
        mixed = self.generate("mixed")
        self.assertEqual(mixed[0], xhttp)
        self.assertEqual(self.generate("hy2"), [mixed[1]])
        self.assertEqual(self.generate("xhttp"), [xhttp])
        self.assertEqual(self.generate("mixed"), mixed)
        self.configure("mixed", domain="new.example.com", port=8443)
        self.run_cmd("generate")
        items = json.loads(self.run_cmd("show", "selected"))["inbounds"]
        self.assertEqual([i["port"] for i in items], [8443, 8443])
        self.assertEqual([i["tag"] for i in items], [i["tag"] for i in mixed])
        self.assertEqual(items[0]["streamSettings"]["realitySettings"]["privateKey"],
                         xhttp["streamSettings"]["realitySettings"]["privateKey"])

    def test_validation_before_replacement_and_force_backup(self):
        original, = self.generate("xhttp")
        before = self.snapshot()
        self.run_cmd("generate", "--force", "--test", fail=True, MOCK_DOCKER="1")
        self.run_cmd("test", "selected", fail=True, MOCK_DOCKER="1")
        self.assertEqual(self.snapshot(), before)
        self.run_cmd("generate", "--force", "--test")
        item = json.loads(self.run_cmd("show", "selected"))["inbounds"][0]
        self.assertNotEqual(item["tag"], original["tag"])
        backup, = list((self.directory / "history").glob("*/xhttp.json"))
        self.assertEqual(backup.read_bytes(), before[Path("xhttp.json")][0])

    def test_corrupt_mismatched_and_changed_files(self):
        self.generate("xhttp")
        profile = self.directory / "xhttp.json"
        exported = json.loads(profile.read_bytes())
        exported["inbounds"][0]["port"] = 8443
        profile.write_bytes(json.dumps(exported).encode())
        before = self.snapshot()
        self.run_cmd("generate", fail=True)
        self.run_cmd("generate", "--from", "state/configs/xhttp.json", fail=True)
        self.run_cmd("show", "selected", fail=True)
        self.assertEqual(self.snapshot(), before)
        profile.write_bytes(b'{"privateKey":"SECRET_NODE_KEY"}')
        self.run_cmd("generate", "--from", "state/configs/xhttp.json", fail=True)
        self.run_cmd("show", "../../answers.env", fail=True)

    def test_plan_and_untrusted_answers(self):
        self.run_cmd("check", RW_PLAN_PROFILE="hy2", RW_PLAN_HYSTERIA="yes",
                     RW_PLAN_DOMAIN="node.example.com", RW_PLAN_USE_SELFSTEAL="no")
        self.assertFalse(self.directory.exists())
        self.configure("hy2", domain="", site="no")
        self.run_cmd("generate", fail=True)
        self.configure("xhttp", domain="$(touch PWN)")
        self.run_cmd("generate", fail=True)
        self.configure("xhttp")
        with self.answers.open("ab") as stream:
            stream.write(b"\ntouch PWN\n")
        self.run_cmd("generate")
        self.assertFalse((self.root / "PWN").exists())
