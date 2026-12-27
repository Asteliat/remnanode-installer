"""Офлайн-экспорт и импорт профиля без запуска установщика, Docker или панели."""
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
EXPORT = ROOT / "tools/export_profile.py"
DOMAIN = "node.example.com"
BASH = os.environ.get("BASH_EXE") or (
    r"C:\Program Files\Git\bin\bash.exe" if os.name == "nt" else shutil.which("bash")
)


class ExportProfile(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def export(self, mode, path, *options, domain=DOMAIN, fail=False, script=EXPORT):
        result = subprocess.run(
            [sys.executable, "-I", "-X", "utf8", script, mode, domain, path, *options],
            cwd=self.root, capture_output=True, text=True, encoding="utf-8", timeout=40)
        self.assertEqual(result.returncode, 2 if fail else 0, result.stderr)
        return result.stdout + result.stderr

    def test_all_modes(self):
        cases = {"xhttp": ["xhttp"], "mixed": ["hysteria", "xhttp"], "hy2": ["hysteria"],
                 "grpc": ["grpc"], "tcp": ["raw"]}
        for mode, networks in cases.items():
            with self.subTest(mode=mode):
                path = self.root / f"{mode}.json"
                log = self.export(mode, path)
                if os.name == "posix":
                    self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
                items = json.loads(path.read_bytes())["inbounds"]
                self.assertCountEqual([i["streamSettings"]["network"] for i in items], networks)
                for item in items:
                    self.assertEqual(item["port"], 443)
                    stream = item["streamSettings"]
                    if stream["network"] == "hysteria":
                        self.assertEqual(stream["tlsSettings"]["serverName"], DOMAIN)
                        self.assertIn("fullchain.crt", log)
                    else:
                        reality = stream["realitySettings"]
                        self.assertEqual(reality["target"], "127.0.0.1:9443")
                        self.assertEqual(reality["serverNames"], [DOMAIN])
                        secrets = [reality["privateKey"], *reality["shortIds"]]
                        self.assertFalse(any(value in log for value in secrets),
                                         "Секрет REALITY попал в вывод экспортера")

    def test_mixed_import_with_custom_ports(self):
        profile = self.root / "mixed.json"
        self.export("mixed", profile, "--port", "8443", "--caddy-port", "10443")
        original = json.loads(profile.read_bytes())
        self.assertEqual([item["port"] for item in original["inbounds"]], [8443, 8443])
        # Установщик передаёт --profile-from как --from встроенному rw-configs.sh.
        script = (ROOT / "install.sh").read_text(encoding="utf-8").split(
            "<<'CONFIGS_EOF'\n", 1)[1].split("\nCONFIGS_EOF", 1)[0]
        if os.name == "nt":
            script = script.replace("exec python3 -I - ", "exec python -I -X utf8 - ")
        (self.root / "rw-configs.sh").write_bytes(script.encode())
        (self.root / "answers.env").write_bytes((
            f"PROFILE=mixed\nDOMAIN={DOMAIN}\nHYSTERIA=yes\nUSE_SELFSTEAL=yes\n"
            "CONNECT_PORT=8443\nSELFSTEAL_PORT=10443\n").encode())
        result = subprocess.run(
            [BASH, "--noprofile", "--norc", "rw-configs.sh", "generate", "--from", profile.name],
            cwd=self.root, env=dict(os.environ, RW_STATE_DIR="."),
            capture_output=True, text=True, encoding="utf-8", timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        imported = self.root / "configs/hysteria2.json"
        self.assertTrue(json.loads(imported.read_bytes()) == original, "Импорт изменил профиль")

    def test_invalid_ports_and_domains_leave_no_file(self):
        path = self.root / "invalid.json"
        for options in [("--port", "0"), ("--port", "65536"), ("--caddy-port", "0"),
                        ("--caddy-port", "65536"), ("--port", "80"), ("--caddy-port", "80"),
                        ("--port", "8443", "--caddy-port", "8443")]:
            with self.subTest(options=options):
                self.export("mixed", path, *options, fail=True)
                self.assertFalse(path.exists())
        for domain in ("https://node.example.com", "node.example.com:443", "node.example.com/path"):
            with self.subTest(domain=domain):
                self.export("xhttp", path, domain=domain, fail=True)
                self.assertFalse(path.exists())

    def test_refuse_overwrite(self):
        path = self.root / "existing.json"
        path.write_bytes(b"keep")
        self.export("xhttp", path, fail=True)
        self.assertEqual(path.read_bytes(), b"keep")

    def test_refuse_dangling_symlink(self):
        path = self.root / "link.json"
        target = self.root / "target.json"
        try:
            path.symlink_to(target)
        except OSError as exc:
            if getattr(exc, "winerror", None) == 1314:
                self.skipTest("Нет прав на создание символических ссылок в Windows")
            raise
        self.export("mixed", path, fail=True)
        self.assertTrue(path.is_symlink())
        self.assertFalse(target.exists())

    def test_refuse_output_in_repository(self):
        repo = self.root / "repo"
        (repo / ".git").mkdir(parents=True)
        (repo / "tools").mkdir()
        script = repo / "tools/export_profile.py"
        shutil.copyfile(EXPORT, script)
        path = repo / "tools/private.json"
        self.export("mixed", path, script=script, fail=True)
        self.assertFalse(path.exists())
