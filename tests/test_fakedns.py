"""Проверки клиентской копии. Внешних запросов и запуска службы нет."""
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "tools/fakedns.py"
EXAMPLES = ROOT / "docs/examples"
BASE = (EXAMPLES / "fakedns-client.json").read_text(encoding="utf-8")
OVERLAY = json.loads((EXAMPLES / "fakedns-overlay.json").read_text(encoding="utf-8"))
XRAY = os.getenv("XRAY_BIN") or shutil.which("xray")
ARGS = ("--inbound", "local-proxy", "--domain", "probe.example.test")


class FakeDnsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.source = Path(tmp.name, "client.json")
        self.output = Path(tmp.name, "copy.json")
        self.source.write_text(BASE, encoding="utf-8")

    def invoke(self, args=ARGS, output=None, ok=True):
        before = self.source.read_bytes()
        result = subprocess.run([sys.executable, "-X", "utf8", SCRIPT, self.source,
                                 output or self.output, *args], capture_output=True,
                                encoding="utf-8", timeout=10)
        self.assertEqual(self.source.read_bytes(), before)
        self.assertEqual(result.returncode == 0, ok, result.stderr)
        self.assertNotIn("sensitive-placeholder", result.stdout + result.stderr)
        if ok and os.name == "posix":
            self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o600)
        return result

    def test_patch_matches_manual_example(self):
        self.invoke()
        actual = json.loads(self.output.read_text(encoding="utf-8"))
        example = json.loads(BASE)
        self.assertEqual(OVERLAY[0], {"op": "test", "path": "/inbounds/0/tag",
                                      "value": example["inbounds"][0]["tag"]})
        self.assertEqual([(v["op"], v["path"]) for v in OVERLAY[1:]], [
            ("add", "/fakedns"), ("add", "/dns/servers/-"), ("add", "/inbounds/0/sniffing")])
        example["fakedns"] = OVERLAY[1]["value"]
        example["dns"]["servers"].append(OVERLAY[2]["value"])
        example["inbounds"][0]["sniffing"] = OVERLAY[3]["value"]
        self.assertEqual(actual, example)
        self.assertEqual(actual["dns"]["servers"][0], "192.0.2.53")
        self.assertEqual(actual["dns"]["servers"][1]["domains"], ["full:probe.example.test"])
        self.assertTrue(actual["dns"]["servers"][1]["skipFallback"])
        self.assertEqual(actual["outbounds"][0]["protocol"], "blackhole")
        guide = (ROOT / "docs/FAKEDNS.md").read_text(encoding="utf-8")
        snippets = re.findall(r"```json\n(.*?)\n```", guide, re.S)
        self.assertEqual([json.loads(s) for s in snippets], [op["value"] for op in OVERLAY[1:]])

    def test_existing_sniffers_and_second_inbound_preserved(self):
        obj = json.loads(BASE)
        obj["dns"]["queryStrategy"] = "UseIP"
        obj["inbounds"][0]["sniffing"] = {
            "enabled": True, "destOverride": ["tls", "http"], "metadataOnly": False}
        obj["inbounds"].insert(0, {"tag": "untouched", "protocol": "http",
                                    "listen": "127.0.0.1", "port": 10809})
        obj["remarks"] = "sensitive-placeholder"
        self.source.write_text(json.dumps(obj), encoding="utf-8")
        self.invoke()
        result = json.loads(self.output.read_text(encoding="utf-8"))
        self.assertEqual(result["inbounds"][0], obj["inbounds"][0])
        self.assertEqual(result["inbounds"][1]["sniffing"]["destOverride"], ["tls", "http", "fakedns"])
        self.assertEqual(result["fakedns"][1]["ipPool"], "2001:2::/48")
        self.assertEqual(result["routing"], obj["routing"])
        self.assertEqual(result["remarks"], obj["remarks"])

    def test_explicit_tag_and_exact_name_required(self):
        for args in ((), ARGS[:2], ("--inbound", "absent", *ARGS[2:]),
                     *(ARGS[:-1] + (name,) for name in ("*.test", "192.0.2.53", "example.test:80",
                                                       "full:example.test", "a..test"))):
            with self.subTest(args=args):
                self.invoke(args=args, ok=False)
                self.assertFalse(self.output.exists())

    def test_conflicts_and_happ_data_rejected(self):
        cases = [
            '{"RemoteDNSIP":"192.0.2.53","FakeDNS":"false","Name":"sensitive-placeholder"}',
            BASE.replace('"dns": {', '"dns": {}, "dns": {'),
            BASE.replace('"socks"', '"vless"'),
            BASE.replace('"127.0.0.1"', '"0.0.0.0"'),
            BASE.replace('"port": 53', '"port": 80'),
            BASE.replace('"AsIs"', '"IPOnDemand"'),
            BASE.replace('"192.0.2.53"', '"198.19.0.1"'),
            BASE.replace('"192.0.2.53"', '"fakedns"'),
            BASE.replace('"udp": true', '"udp": false'),
            BASE.replace('"protocol": "dns"', '"protocol": "freedom"'),
            BASE.replace('"settings":', '"sniffing":{"routeOnly":true},"settings":'),
            BASE.replace('"dns": {', '"remarks":"probe.example.test","dns": {'),
            '{"dns": "sensitive-placeholder",',
        ]
        for index, content in enumerate(cases):
            with self.subTest(case=index):
                self.source.write_text(content, encoding="utf-8")
                self.invoke(ok=False)
                self.assertFalse(self.output.exists())

    def test_no_overwrites_or_repeat_overlay(self):
        self.invoke(output=self.source, ok=False)
        self.invoke()
        original = self.output.read_bytes()
        self.invoke(ok=False)
        self.assertEqual(original, self.output.read_bytes())
        self.source.write_bytes(original)
        self.output.unlink()
        self.invoke(ok=False)
        self.assertFalse(self.output.exists())

    @unittest.skipUnless(XRAY, "Для проверки ядром задайте XRAY_BIN")
    def test_core_parses_example_without_starting_it(self):
        for strategy in ("UseIPv4", "UseIP"):
            self.source.write_text(BASE.replace("UseIPv4", strategy), encoding="utf-8")
            self.invoke()
            for config in (self.source, self.output):
                result = subprocess.run([XRAY, "run", "-test", "-config", config],
                                        capture_output=True, timeout=15)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.output.unlink()


if __name__ == "__main__":
    unittest.main()
