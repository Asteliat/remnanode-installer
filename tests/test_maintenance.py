"""Настоящие встроенные обработчики в изолированном каталоге."""
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

INSTALL = (Path(__file__).resolve().parents[1] / "install.sh").read_text(encoding="utf-8")
BASH = os.environ.get("TEST_BASH") or (r"C:\Program Files\Git\bin\bash.exe" if os.name == "nt" else shutil.which("bash"))


def script(tag):
    return INSTALL.split("<<'" + tag + "'\n", 1)[1].split("\n" + tag, 1)[0]


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.folder = self.root / "var/backups/remnanode"
        self.state = self.root / "etc/remnawave-setup"
        self.node = self.root / "opt/remnanode"
        (self.state / "configs").mkdir(parents=True)
        self.node.mkdir(parents=True)
        self.folder.mkdir(parents=True)
        (self.state / "answers.env").write_text("SCHEMA='2'\nPROFILE='xhttp'\nNODE_PORT='2222'\n")
        (self.state / "configs/meta.env").write_text("KEY='secret-value'\n")
        (self.state / "configs/xhttp.json").write_text('{"inbounds":[{"protocol":"vless"}]}')
        sha = hashlib.sha256((self.state / "configs/xhttp.json").read_bytes()).hexdigest()
        (self.state / "configs/.active").write_text(json.dumps({"mode": "xhttp", "sha256": sha}))
        (self.node / ".env").write_text("NODE_PORT=2222\nSECRET_KEY=secret-value\n")
        (self.node / "docker-compose.yml").write_text("services:\n  remnanode: {}\n")

    def invoke(self, *args, success=True):
        code = script("BACKUP_EOF").split("<<'ARCHIVE_PY'\n", 1)[1].split("\nARCHIVE_PY", 1)[0]
        code = code.replace('ROOT = Path("/")', 'ROOT = Path.cwd()')
        env = dict(os.environ, PATH="", PYTHONUTF8="1")
        proc = subprocess.run([sys.executable, "-X", "utf8", "-", *map(str, args)], input=code,
                              cwd=self.root, env=env, encoding="utf-8", capture_output=True, timeout=15)
        self.assertEqual(proc.returncode == 0, success, proc.stdout + proc.stderr)
        self.assertNotIn("secret-value", proc.stdout + proc.stderr)
        return proc.stdout.strip()

    def test_roundtrip_preview_legacy_names_and_rotation(self):
        archive = Path(self.invoke("create"))
        legacy = self.folder / "remnanode-legacy.tar.gz"
        shutil.copy(archive, legacy)
        self.assertEqual(set(self.invoke("list").splitlines()), {str(archive), str(legacy)})
        self.assertIn("meta.env", self.invoke("verify", archive))
        env = self.node / ".env"
        env.write_text("changed")
        self.invoke("restore", legacy, "--dry-run")
        self.assertEqual(env.read_text(), "changed")
        self.assertFalse((self.state / "managed.sha256").exists())
        self.invoke("restore", legacy)
        self.assertIn("secret-value", env.read_text())
        self.assertEqual((self.state / "managed.sha256").read_text(),
                         f"{hashlib.sha256(env.read_bytes()).hexdigest()}  {env}\n")
        self.assertTrue(list(self.folder.glob("before-restore-*/opt/remnanode/.env")))
        for i in range(12):
            shutil.copy(archive, self.folder / f"remnawave-{i}.tar.gz")
        (self.state / "configs/meta.env").unlink()
        self.invoke("create", success=False)
        self.assertEqual(len(self.invoke("list").splitlines()), 14)

    def test_corruption_unsafe_members_and_truncated_stream(self):
        archive = Path(self.invoke("create"))
        archive.write_bytes(archive.read_bytes()[:-6])
        self.invoke("restore", archive, success=False)
        for name, kind in [("../escape", tarfile.REGTYPE), ("/absolute", tarfile.REGTYPE),
                           ("etc/remnawave-setup/configs/link", tarfile.SYMTYPE),
                           ("opt/remnanode/.env", tarfile.LNKTYPE), ("etc/other", tarfile.REGTYPE)]:
            with self.subTest(name=name), tarfile.open(archive, "w:gz") as tar:
                tar.add(self.state, "etc/remnawave-setup")
                tar.add(self.node, "opt/remnanode")
                entry = tarfile.TarInfo(name)
                entry.type = kind
                entry.linkname = "/outside"
                tar.addfile(entry)
            self.invoke("restore", archive, success=False)
        self.assertFalse(list(self.folder.glob("before-restore-*")))

    def test_legacy_missing_keys_reported_and_shell_rejected(self):
        archive = self.folder / "remnawave-20260101-010203.tar.gz"
        for answers in [b"NODE_PORT='2222'\n", b"NODE_PORT=$(id)\n", b"PATH='/tmp'\n"]:
            with tarfile.open(archive, "w:gz") as tar:
                entry = tarfile.TarInfo("etc/remnawave-setup/answers.env")
                entry.size = len(answers)
                tar.addfile(entry, io.BytesIO(answers))
                tar.add(self.node, "opt/remnanode")
            if answers.startswith(b"NODE_PORT='"):
                self.assertIn("1.3.5", self.invoke("verify", archive))
            else:
                self.invoke("restore", archive, success=False)


@unittest.skipUnless(BASH, "Нужен Bash")
class DoctorTests(unittest.TestCase):
    def run_doctor(self, *args, failed=False):
        code = script("HEALTH_EOF").replace("/etc/remnawave-setup/", "./").replace(
            "/opt/remnanode/.env", "./node.env").replace("/var/lib/rw-healthcheck", "./state").replace(
            "/usr/local/sbin/rw-ufw.sh", "./ufw").replace("/usr/local/sbin/rw-configs.sh", "configs")
        mocks = r'''
docker() { case "$*" in *Running*) echo true ;; *RestartCount*) echo 0 ;; esac; }
df() { printf 'hdr\ndisk 0 0 0 2%%\n'; }
timeout() { return 0; }
configs() { echo secret-value; return 0; }
ufw() { printf 'Status: active\n2222/tcp ALLOW IN 192.0.2.1\n'; }
check_api_firewall() { return 0; }
check_port_owner() { [ "$FAIL" != yes ]; }
ss() { [[ "$*" != *":443"* ]] && echo listening; }
'''
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "answers.env").write_text(
                "PROFILE=xhttp\nPANEL_IP=192.0.2.1\nNODE_PORT=2222\nSECRET_KEY=secret-value\n")
            proc = subprocess.run([BASH, "--noprofile", "--norc", "-s", "--", "--report", "--json", *args],
                                  input=mocks + code, cwd=tmp, encoding="utf-8", capture_output=True,
                                  env=dict(os.environ, FAIL="yes" if failed else "no"), timeout=15)
        self.assertNotIn("192.0.2.1", proc.stdout)
        self.assertNotIn("secret-value", proc.stdout)
        return proc.returncode, json.loads(proc.stdout)

    def test_strict_scope_and_port_owner(self):
        rc, data = self.run_doctor("--strict")
        self.assertEqual(rc, 0, data)
        self.assertEqual(data["panel"], "unverified")
        self.assertEqual(data["client"], "unverified")
        rc, data = self.run_doctor("--strict", "--full")
        self.assertEqual(rc, 1)
        self.assertEqual(data["checks"]["tcp"], "fail")
        rc, data = self.run_doctor("--strict", failed=True)
        self.assertEqual(rc, 1)
        self.assertEqual(data["checks"]["port"], "fail")
        rc, data = self.run_doctor(failed=True)
        self.assertEqual(rc, 0)
        self.assertEqual(data["status"], "fail")
