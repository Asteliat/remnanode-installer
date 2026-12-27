"""Run only Bash dialogue functions with synthetic input."""
import subprocess
import unittest
from test_installer import BASH, function, SOURCE


def reply(lines, body):
    script = ("set -eu\nASSUME_YES=false; C_BLD=; C_OFF=\n"
              "warn() { echo retry >&2; }; die() { exit 1; }\n"
              + function("ask_yesno") + "\n" + function("confirm_install") + "\n" + body)
    return subprocess.run([BASH, "--norc", "--noprofile", "-c", script],
                          encoding="utf-8", input=lines, capture_output=True, timeout=4)


class Dialog(unittest.TestCase):
    def test_reject(self):
        for val in ("n\n", "нет\n", "Н\n", "NO\n", "", "\n", "??\n"):
            with self.subTest(reply=repr(val)):
                result = reply(val, "confirm_install && echo applied")
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("applied", result.stdout)

    def test_consent(self):
        for val in ("Y\n", "Yes\n", "Да\n", "не знаю\ny\n"):
            with self.subTest(reply=repr(val)):
                result = reply(val, "confirm_install && echo applied")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("applied", result.stdout)

    def test_hints_and_defaults(self):
        self.assertNotRegex(SOURCE, r"[Дд]/[Нн]")
        result = reply("\n\n", 'ask_yesno a prompt y; ask_yesno b prompt n; echo "$a $b"')
        self.assertEqual(result.stdout.strip(), "yes no")
