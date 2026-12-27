"""Регрессии nodego: настоящие функции, команды и пути только в песочнице."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "nodego.sh").read_text(encoding="utf-8")
BASH = os.environ.get("TEST_BASH") or (r"C:\Program Files\Git\bin\bash.exe" if os.name == "nt" else shutil.which("bash"))


def function(name):
    match = re.search(r"^" + re.escape(name) + r"\(\) [({].*?^[})]\s*$", SOURCE, re.M | re.S)
    if not match:
        raise AssertionError("Функция не найдена: " + name)
    return match.group(0)


BASE = r'''
set -uo pipefail
cd "$TEST_ROOT" || exit 99
ROOT=$PWD
mkdir -p "$ROOT/tmp" "$ROOT/state" "$ROOT/etc/cloud/cloud.cfg.d" "$ROOT/etc/systemd/resolved.conf.d" "$ROOT/bin"
STATE_DIR="$ROOT/state"
NODE_DIR="$ROOT/node"
SELFSTEAL_DIR="$ROOT/caddy"
UPDATE_LOG="$ROOT/update.log"
HY_CERT="$ROOT/cert"
CERT_SYNC="$ROOT/bin/cert-sync"
C_BLD= C_OFF= C_DIM=
NODEGO_CLI=true
USE_SELFSTEAL=no
HYSTERIA=no
CONNECT_PORT=443
RAW_BASE=https://invalid.test
say() { echo "$*"; }
hdr() { :; }
dim() { :; }
note() { :; }
warn() { echo "WARN $*"; }
err() { echo "ERROR $*"; }
ok() { echo "OK $*"; }
load_conf() { :; }
need_root() { :; }
confirm() { return 0; }
sleep() { :; }
# Не допускаем реального обращения к сети, контейнерам и пакетному менеджеру.
curl() { echo 'unexpected curl' >&2; return 97; }
wget() { echo 'unexpected wget' >&2; return 97; }
apt-get() { echo 'unexpected apt-get' >&2; return 97; }
docker() { return 19; }
systemctl() { return 19; }
resolvectl() { return 19; }
ufw() { return 19; }
getent() { return 19; }
set_answer() { printf '%s=%s\n' "$1" "$2" >> "$ROOT/answers.log"; }
'''

PRESET_HELPERS = ["load_templates", "preset_digest", "install_preset"]
PRESET_MOCK = r'''
TEMPLATES_BASE=https://invalid.test
mkdir -p "$SELFSTEAL_DIR"
ops_lock() { :; }
curl() {
    printf '%s\n' "$*" >> "$ROOT/curl.args"
    cp "$TEST_PRESETS/shop/index.html" "${@: -1}"
}
docker() { echo "$*" >> "$ROOT/docker.log"; }
'''

DNS_MOCK = r'''
# dns_path заменяет только карту путей, сама транзакция остаётся исходной.
dns_path() {
    case "$1" in
        resolved.conf) echo "$ROOT/etc/systemd/resolved.conf" ;;
        resolv.conf) echo "$ROOT/etc/resolv.conf" ;;
        cloud.conf) echo "$ROOT/etc/cloud/cloud.cfg.d/99-remnawave-resolv.cfg" ;;
        adguard.conf) echo "$ROOT/etc/systemd/resolved.conf.d/99-adguard-dot.conf" ;;
        *) return 1 ;;
    esac
}
printf 'disabled\n' > "$ROOT/enabled"
printf 'inactive\n' > "$ROOT/active"
printf 'nameserver 192.0.2.53\n' > "$(dns_path resolv.conf)"
printf '[Resolve]\nDNS=192.0.2.53\n' > "$(dns_path resolved.conf)"
printf 'old cloud settings\n' > "$(dns_path cloud.conf)"
systemctl() {
    echo "$*" >> "$ROOT/systemctl.log"
    if [ "${FAIL:-}" = "$1" ] && [ ! -e "$ROOT/failed" ]; then touch "$ROOT/failed"; return 23; fi
    case "$1" in
        is-enabled) cat "$ROOT/enabled" ;;
        is-active) if [ "${2:-}" = --quiet ]; then grep -qx active "$ROOT/active"; else cat "$ROOT/active"; fi ;;
        enable) echo enabled > "$ROOT/enabled" ;;
        disable) echo disabled > "$ROOT/enabled" ;;
        restart) echo active > "$ROOT/active" ;;
        stop) echo inactive > "$ROOT/active" ;;
        *) return 97 ;;
    esac
}
resolvectl() { [ "${FAIL:-}" != resolvectl ]; }
getent() { [ "${FAIL:-}" != dns ]; }
# timeout запускает только заглушки; настоящий DNS не вызывается.
timeout() { shift; "$@"; }
# Git Bash не обязан уметь создавать симлинки; замену здесь моделируем файлом.
ln() {
    [ "${FAIL:-}" != ln ] || return 24
    printf 'stub resolver\n' > "${@: -1}"
}
'''


@unittest.skipUnless(BASH, "Нужен Bash")
class NodegoTests(unittest.TestCase):
    def run_shell(self, names, body, args=(), main=False):
        code = BASE + "\n" + function("pause") + "\n"
        for name in names:
            code += function(name) + "\n"
        # Перенаправляем фиксированные пути внешних скриптов до их запуска.
        code = code.replace("/usr/local/sbin/", "$ROOT/bin/")
        code = code.replace("/usr/local/share/remnanode/", "$ROOT/bin/")
        code += body + "\n"
        if main:
            code += SOURCE.split("# ------------------------------------------------------------------- главное\n", 1)[1].split("\nwhile true; do", 1)[0]
        with tempfile.TemporaryDirectory(prefix="nodego-test-") as tmp:
            env = dict(os.environ, TEST_ROOT=Path(tmp).as_posix(), TEST_PRESETS=(ROOT / "templates").as_posix())
            result = subprocess.run([BASH, "--noprofile", "--norc", "-s", "--", *args], input=code,
                                    text=True, encoding="utf-8", errors="replace", capture_output=True, env=env, timeout=20)
        return result

    def assert_shell(self, names, body, expected=0, **kwargs):
        result = self.run_shell(names, body, **kwargs)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return result

    def test_main_propagates_cli_errors(self):
        for command in ("update", "restore", "backup", "doctor", "hysteria", "swap"):
            with self.subTest(command=command):
                self.assert_shell(["cli"], r'''
for name in rw-node-update.sh rw-backup.sh rw-healthcheck.sh; do
 printf '#!/usr/bin/env bash\nexit 37\n' > "$ROOT/bin/$name"
 chmod +x "$ROOT/bin/$name"
done
cli_hysteria() { return 37; }
cli_swap() { return 37; }
''', 37, args=(command, "test"), main=True)

    def test_dns_cli_dispatch_and_failure(self):
        for mode in ("on", "off"):
            with self.subTest(mode=mode):
                self.assert_shell(["cli"], 'dns_change() { [ "$1" = "' + mode + '" ] || return 98; return 27; }',
                                  27, args=("dns", mode), main=True)
        self.assert_shell(["cli"], "dns_change() { return 98; }", 1, args=("dns",), main=True)
        self.assert_shell(["cli"], "dns_change() { return 98; }", 1, args=("dns", "unknown"), main=True)

    def test_main_success_and_unknown(self):
        self.assert_shell(["cli"], "", args=("--help",), main=True)
        self.assert_shell(["cli"], "", 1, args=("no-such-command",), main=True)

    def test_pause_preserves_error(self):
        self.assert_shell([], "(exit 29); pause", 29)

    def test_check_alias_passes_report_options_and_status(self):
        for command in ("doctor", "check", "checks"):
            for options in ((), ("--json", "--full", "--strict")):
                with self.subTest(command=command, options=options):
                    result = self.assert_shell(["cli"], r'''
cat > "$ROOT/bin/rw-healthcheck.sh" <<'STUB'
#!/usr/bin/env bash
echo "$*"
exit 37
STUB
chmod +x "$ROOT/bin/rw-healthcheck.sh"
''', 37, args=(command, *options), main=True)
                    self.assertEqual(result.stdout.strip(), " ".join(("--report", *options)))

    def test_retired_checks_cannot_download_or_execute(self):
        result = self.assert_shell(["cli"], r'''
curl() { exit 91; }
wget() { exit 92; }
for mode in ip region bench-ru bench yabs instagram dpi cpu quick; do
    cli check "$mode"; rc=$?
    [ "$rc" = 2 ] || exit 80
done
''')
        self.assertIn("nodego doctor", result.stdout + result.stderr)
        self.assertNotRegex(SOURCE, r"(?m)^(?:check_run|check_dl|menu_checks|ensure_pkgs|sysbench_cpu)\(")
        self.assertNotIn("$RAW_BASE/install.sh", SOURCE)

    def test_help_only_lists_supported_diagnostics(self):
        result = self.assert_shell(["cli"], "cli --help")
        self.assertIn("nodego check", result.stdout)
        self.assertIn("--strict", result.stdout)
        self.assertNotRegex(result.stdout, r"(?i)bench|yabs|instagram|dpi")

    def test_update_wrapper_failure(self):
        self.assert_shell(["update_now"], r'''
printf '#!/usr/bin/env bash\nexit 34\n' > "$ROOT/bin/rw-node-update.sh"
chmod +x "$ROOT/bin/rw-node-update.sh"
update_now
''', 34)

    def test_restore_wrapper_failure(self):
        self.assert_shell(["restore_menu"], r'''
printf '#!/usr/bin/env bash\nexit 35\n' > "$ROOT/bin/rw-backup.sh"
chmod +x "$ROOT/bin/rw-backup.sh"
touch "$ROOT/archive.tar.gz"
ls() { echo "$ROOT/archive.tar.gz"; }
restore_menu <<<'1'
''', 1)

    def test_restore_restart_failure(self):
        self.assert_shell(["restore_menu"], r'''
printf '#!/usr/bin/env bash\nexit 0\n' > "$ROOT/bin/rw-backup.sh"
chmod +x "$ROOT/bin/rw-backup.sh"
touch "$ROOT/archive.tar.gz"
ls() { echo "$ROOT/archive.tar.gz"; }
restore_menu <<<'1'
''', 1)

    def test_restart_failure_not_hidden_by_running(self):
        self.assert_shell(["restart_node"], 'mkdir "$NODE_DIR"; touch "$NODE_DIR/docker-compose.yml"; node_running() { :; }; restart_node', 1)

    def test_hysteria_wrappers_failure(self):
        self.assert_shell(["hy_test"], "cfg_run() { return 25; }; hy_test", 1)
        self.assert_shell(["hy_core"], "node_xray_version() { :; }; hy_core", 1)

    def test_swap_local_helper_receives_valid_size_and_propagates_errors(self):
        self.assert_shell(["cli", "swap_apply", "cli_swap"], r'''
curl() { exit 91; }
wget() { exit 92; }
swap_show() { :; }
cat > "$ROOT/bin/swap.sh" <<'STUB'
printf '%s\n' "$*" >> called
exit 36
STUB
for size in auto 128 512M 1G 2g; do
    cli swap "$size"; rc=$?
    [ "$rc" = 36 ] || exit 80
    grep -Fxq -- "--swap-only --swap-size $size --yes" called || exit 81
done
''')

    def test_swap_fails_closed_when_missing_or_invalid(self):
        result = self.assert_shell(["cli", "swap_apply", "cli_swap"], r'''
curl() { exit 91; }
wget() { exit 92; }
cli swap 1G; rc=$?
[ "$rc" = 1 ] || exit 80
printf 'touch called\n' > "$ROOT/bin/swap.sh"
for value in off 0 1M 08G 2.5G '--yes' '1G; true' '1M2G' '1GB'; do
    ! cli swap "$value" || exit 81
done
! cli swap 1G extra || exit 82
[ ! -e called ]
''')
        self.assertIn("--manager-only", result.stdout + result.stderr)

    def test_swap_auto_cancellation_never_writes(self):
        self.assert_shell(["cli", "swap_apply", "cli_swap", "confirm"], r'''
swap_show() { echo status >> seen; }
printf 'touch called\n' > "$ROOT/bin/swap.sh"
cli swap </dev/null
cli swap auto <<<""
cli swap auto <<<"нет"
[ -s seen ] && [ ! -e called ]
''')

    def test_ports_is_read_only_and_propagates_status_failure(self):
        self.assert_shell(["cli", "ports_list"], r'''
have() { [ "$1" = ufw ]; }
ufw() { echo "$*" >> called; [ "$*" = "status verbose" ] && [ "$FAIL" = no ]; }
FAIL=no
cli ports || exit 80
FAIL=yes
cli ports; rc=$?
[ "$rc" = 1 ] || exit 81
! cli ports add 443 || exit 82
! cli ports delete 1 || exit 83
[ "$(wc -l < called)" = 2 ] && [ "$(grep -c '^status verbose$' called)" = 2 ]
''')
        self.assertNotRegex(SOURCE, r"(?m)^(?:ports_add|ports_del|menu_ports)\(")

    def test_autoupdate_failure_does_not_persist(self):
        self.assert_shell(["toggle_autoupdate"], r'''
systemctl() { case "$1" in cat|is-enabled) return 0 ;; *) return 29 ;; esac; }
toggle_autoupdate; rc=$?
[ "$rc" = 1 ] && [ ! -e "$ROOT/answers.log" ]
''')

    def dns(self, body):
        return self.assert_shell(["dns_snapshot", "dns_restore", "dns_probe", "dns_change"], DNS_MOCK + body)

    def test_dns_roundtrip_restores_files_and_service(self):
        self.dns(r'''
dns_change on || exit 80
grep -q 'USE_DNS=yes' "$ROOT/answers.log" || exit 81
[ -f "$STATE_DIR/dns-backup/complete" ] || exit 82
dns_change off || exit 83
grep -qx 'nameserver 192.0.2.53' "$(dns_path resolv.conf)" || exit 84
grep -qx 'DNS=192.0.2.53' "$(dns_path resolved.conf)" || exit 85
grep -qx 'old cloud settings' "$(dns_path cloud.conf)" || exit 86
[ ! -e "$(dns_path adguard.conf)" ] && [ ! -e "$STATE_DIR/dns-backup" ] || exit 87
grep -qx inactive "$ROOT/active" && grep -qx disabled "$ROOT/enabled"
''')

    def test_dns_enable_failures_restore_original(self):
        for fail in ("enable", "restart", "resolvectl", "ln", "dns"):
            with self.subTest(fail=fail):
                self.dns("FAIL=" + fail + r'''
dns_change on; rc=$?
[ "$rc" != 0 ] || exit 80
[ ! -e "$ROOT/answers.log" ] || exit 81
grep -qx 'nameserver 192.0.2.53' "$(dns_path resolv.conf)" || exit 82
[ ! -e "$(dns_path adguard.conf)" ] || exit 83
[ ! -e "$STATE_DIR/dns-lock" ] || exit 84
grep -qx inactive "$ROOT/active" && grep -qx disabled "$ROOT/enabled"
''')

    def test_dns_disable_failure_rolls_back_and_keeps_snapshot(self):
        self.dns(r'''
dns_change on || exit 80
FAIL=dns
dns_change off; rc=$?
[ "$rc" != 0 ] || exit 81
[ -e "$(dns_path adguard.conf)" ] && [ -f "$STATE_DIR/dns-backup/complete" ] || exit 82
! grep -q 'USE_DNS=no' "$ROOT/answers.log" || exit 83
grep -qx active "$ROOT/active"
''')

    def test_legacy_dns_refuses_destructive_restore(self):
        self.dns(r'''
printf 'legacy\n' > "$(dns_path adguard.conf)"
dns_change off; rc=$?
[ "$rc" != 0 ] && grep -qx legacy "$(dns_path adguard.conf)" && [ ! -e "$ROOT/answers.log" ]
''')

    def test_dns_repeated_enable_preserves_original_snapshot(self):
        self.dns(r'''
dns_change on || exit 80
dns_change on; rc=$?
[ "$rc" != 0 ] || exit 81
grep -qx 'nameserver 192.0.2.53' "$STATE_DIR/dns-backup/resolv.conf"
''')

    @unittest.skipIf(os.name == "nt", "Настоящие симлинки и POSIX-права проверяются в Linux CI")
    def test_dns_real_symlink_and_permissions(self):
        self.dns(r'''
unset -f ln
rm -f "$(dns_path resolv.conf)"
printf 'nameserver 192.0.2.53\n' > "$ROOT/original-resolver"
ln -s "$ROOT/original-resolver" "$(dns_path resolv.conf)"
dns_change on || exit 80
[ "$(stat -c %a "$STATE_DIR/dns-backup")" = 700 ] || exit 81
dns_change off || exit 82
[ -L "$(dns_path resolv.conf)" ] || exit 83
[ "$(readlink "$(dns_path resolv.conf)")" = "$ROOT/original-resolver" ] || exit 84
grep -qx 'nameserver 192.0.2.53' "$ROOT/original-resolver"
''')


    def test_net_dual_rejects_non_host_ip(self):
        prelude = r'''
MODE=single; IP1=192.0.2.10; IP2=""; BIND_IP=0.0.0.0; IFACE=""; GW=""
NET_ENV=$ROOT/state/net.env
iface_for_ip() { echo eth0; }
default_iface() { echo eth0; }
default_gw() { echo 192.0.2.1; }
apply_net() { echo applied >> "$ROOT/applied.log"; }
is_host_ipv4 198.51.100.5 || exit 80
is_host_ipv4 10.0.0.1 || exit 81
! is_host_ipv4 198.51.100.5/24 || exit 82
! is_host_ipv4 0.0.0.0 || exit 83
! is_host_ipv4 255.255.255.255 || exit 84
! is_host_ipv4 01.2.3.4 || exit 85
net_dual_enable <<'INPUT'
'''
        invalid = r'''
INPUT
rc=$?
[ "$rc" -ne 0 ] || exit 86
[ -z "${IP2:-}" ] || exit 87
[ ! -e "$ROOT/applied.log" ] || exit 88
[ ! -e "$NET_ENV" ] || exit 89
'''
        for ip in ("198.51.100.5/24", "0.0.0.0", "255.255.255.255", "001.2.3.4"):
            with self.subTest(ip=ip):
                result = self.run_shell(["is_host_ipv4", "ask", "net_dual_enable"], prelude + ip + invalid)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("адрес хоста", result.stdout)
        accepted = prelude + "198.51.100.50" + r'''
INPUT
rc=$?
[ "$rc" = 0 ] || exit 86
[ "$IP2" = 198.51.100.50 ] || exit 87
[ -e "$ROOT/applied.log" ] || exit 88
'''
        result = self.run_shell(["is_host_ipv4", "ask", "net_dual_enable"], accepted)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_caddy_bind_follows_public_ip_only_for_hy2_https(self):
        self.assert_shell(["patch_caddy_bind"], r'''
CADDYFILE=$ROOT/Caddyfile
for PROFILE in hy2 mixed xhttp; do
    printf '\tdefault_bind 127.0.0.1\n  bind 0.0.0.0\n  bind 0.0.0.0\n' > "$CADDYFILE"
    for BIND_IP in 192.0.2.10 198.51.100.5 0.0.0.0; do
        patch_caddy_bind || exit 80
        [ "$(grep -Fxc "  bind $BIND_IP" "$CADDYFILE")" = 2 ] || exit 81
        https=127.0.0.1
        if [ "$PROFILE" = hy2 ]; then https=$BIND_IP; fi
        grep -Fxq $'\t'"default_bind $https" "$CADDYFILE" || exit 82
    done
done
''')

    def test_hy2_status_reports_public_https_and_hy2_config(self):
        result = self.assert_shell(["show_status", "hy_status"], r'''
USE_SELFSTEAL=yes; PROFILE=hy2; MODE=dual; HYSTERIA=yes
IP1=192.0.2.10; IP2=198.51.100.5; BIND_IP=$IP1; SELFSTEAL_PORT=8443
CONFIGS_DIR=$ROOT/configs; mkdir "$CONFIGS_DIR"; touch "$CONFIGS_DIR/hy2.json"
outbound_check() { :; }
node_xray_version() { :; }
configs_count() { echo 1; }
hy_short_status() { :; }
free() { :; }
df() { :; }
ss() { :; }
show_status
hy_status
''')
        self.assertIn("HTTPS 192.0.2.10:8443", result.stdout)
        self.assertIn("hy2.json", result.stdout)
        self.assertNotIn("127.0.0.1", result.stdout)

    def test_bundled_presets_match_all_release_files_without_network(self):
        self.assert_shell(["load_templates", "preset_digest"], PRESET_MOCK + r'''
load_templates
[ ! -e "$ROOT/curl.args" ] || exit 80
for i in "${!TEMPLATE_KEYS[@]}"; do
    key=${TEMPLATE_KEYS[$i]}
    printf '%s|%s\n' "$key" "${TEMPLATE_DESCS[$i]}" >> "$ROOT/manifest"
    expected=$(preset_digest "$key") || exit 81
    printf '%s  %s\n' "$expected" "$TEST_PRESETS/$key/index.html" | sha256sum --status -c - || exit 82
done
grep -Ev '^#|^$' "$TEST_PRESETS/manifest.tsv" | cmp - "$ROOT/manifest"
''')

    def test_preset_rejects_bad_download_before_replacing_site(self):
        self.assert_shell([*PRESET_HELPERS, "change_preset", "cli"], PRESET_MOCK + r'''
mkdir "$SELFSTEAL_DIR/html"
echo old > "$SELFSTEAL_DIR/html/index.html"
TEMPLATE=studio
curl() { echo corrupt > "${@: -1}"; return "$FAIL"; }
for FAIL in 0 22; do
    ! cli preset shop || exit 80
    ! change_preset <<<1 || exit 81
    grep -qx old "$SELFSTEAL_DIR/html/index.html" || exit 82
    [ "$TEMPLATE" = studio ] && [ ! -e "$ROOT/answers.log" ] && [ ! -e "$ROOT/docker.log" ] || exit 83
    ! compgen -G "$SELFSTEAL_DIR/.preset.*" || exit 84
done
''')

    def test_preset_copy_failure_not_reported_success(self):
        result = self.assert_shell([*PRESET_HELPERS, "change_preset"], PRESET_MOCK + r'''
: > "$SELFSTEAL_DIR/html"
! change_preset <<<1 || exit 80
[ ! -e "$ROOT/answers.log" ] && [ ! -e "$ROOT/docker.log" ] || exit 81
[ -f "$SELFSTEAL_DIR/html" ] || exit 82
''')
        self.assertNotIn("OK", result.stdout)

    def test_preset_menu_publishes_verified_file(self):
        self.assert_shell([*PRESET_HELPERS, "change_preset"], PRESET_MOCK + r'''
change_preset <<<1 || exit 80
[ "$TEMPLATE" = shop ] || exit 81
cmp "$TEST_PRESETS/shop/index.html" "$SELFSTEAL_DIR/html/index.html" || exit 82
grep -qx 'TEMPLATE=shop' "$ROOT/answers.log" || exit 83
grep -qx 'restart selfsteal' "$ROOT/docker.log"
''')

    def test_set_answer_quote_roundtrip(self):
        self.assert_shell(["env_quote", "sed_repl", "set_answer"], r'''
ANSWERS=$ROOT/state/answers.env
printf "TG_CHAT='старое'\nIP1='192.0.2.10'\n" > "$ANSWERS"
val="a'b c&d|e\\f"
set_answer TG_CHAT "$val" || exit 80
set_answer IP1 192.0.2.11 || exit 81
nl="первая
вторая"
set_answer TG_TOKEN "$nl" || exit 82
set_answer TEMPLATE "x'; EVIL=1; #" || exit 83
set_answer TG_CHAT "$nl" || exit 84
( . "$ANSWERS"
  [ "$TG_CHAT" = "$nl" ] || exit 85
  [ "$IP1" = 192.0.2.11 ] || exit 86
  [ "$TG_TOKEN" = "$nl" ] || exit 87
  [ "$TEMPLATE" = "x'; EVIL=1; #" ] || exit 88
  [ -z "${EVIL:-}" ] || exit 89
) || exit 90
''')

    def test_alerts_env_quote_roundtrip(self):
        self.assert_shell(["env_quote", "write_alerts_env"], r'''
STATE_DIR=$ROOT/state; ALERTS_ENV=$ROOT/state/alerts.env
ALERTS=yes
TG_TOKEN="123:AA'&|\\bar"
TG_CHAT="x'y
z"
write_alerts_env || exit 80
( . "$ALERTS_ENV"
  [ "$ALERTS" = yes ] || exit 81
  [ "$TG_TOKEN" = "123:AA'&|\\bar" ] || exit 82
  [ "$TG_CHAT" = "x'y
z" ] || exit 83
) || exit 84
''')

    def test_net_env_invalid_ip2_resets_scheme(self):
        result = self.run_shell(["is_host_ipv4", "load_conf"], r'''
STATE_DIR=$ROOT/state; ANSWERS=$ROOT/state/answers.env
NET_ENV=$ROOT/state/net.env; ALERTS_ENV=$ROOT/state/alerts.env
printf "MODE=dual\nIP1=192.0.2.10\nIP2=198.51.100.5/24\n" > "$NET_ENV"
load_conf
[ "$MODE" = single ] || exit 80
[ -z "$IP2" ] || exit 81
''')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("некорректный IP2", result.stderr)

    def test_restore_index_is_decimal(self):
        body = r'''
confirm() { return 1; }
du() { echo 1M; }
cat > "$ROOT/bin/rw-backup.sh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = list ] || exit 0
i=1; while [ "$i" -le 12 ]; do printf '/var/backups/remnanode/remnanode-%02d.tar.gz\n' "$i"; i=$((i+1)); done
STUB
chmod +x "$ROOT/bin/rw-backup.sh"
restore_menu <<'INPUT'
'''
        for choice, expected in (("010", "remnanode-10.tar.gz"), ("08", "remnanode-08.tar.gz"),
                                 ("12", "remnanode-12.tar.gz")):
            with self.subTest(choice=choice):
                result = self.run_shell(["restore_menu"], body + choice + "\nINPUT\n")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("перезаписаны из " + expected, result.stdout)

    def test_preset_index_is_decimal(self):
        body = PRESET_MOCK + r'''
fixture_digest="$(preset_digest shop)"
preset_digest() { echo "$fixture_digest"; }
load_templates() {
    TEMPLATE_KEYS=(); TEMPLATE_DESCS=()
    for i in 01 02 03 04 05 06 07 08 09 10 11 12; do TEMPLATE_KEYS+=("k$i"); TEMPLATE_DESCS+=("d$i"); done
}
change_preset <<'INPUT'
'''
        for choice, expected in (("010", "k10"), ("08", "k08")):
            with self.subTest(choice=choice):
                tail = "\nINPUT\n[ \"$TEMPLATE\" = " + expected + " ] || exit 80\n"
                tail += "grep -qx 'TEMPLATE=" + expected + "' \"$ROOT/answers.log\" || exit 81\n"
                result = self.run_shell([*PRESET_HELPERS, "change_preset"], body + choice + tail)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_hy_transition_failure_restores_profile_and_flags(self):
        for command, profile, hy, fail in (("hy_enable", "xhttp", "no", "generate"),
                                           ("hy_enable", "xhttp", "no", "firewall"),
                                           ("hy_disable", "mixed", "yes", "firewall")):
            with self.subTest(command=command, fail=fail):
                body = f"PROFILE={profile}; HYSTERIA={hy}; FAIL={fail}\n" + r'''
ANSWERS=$ROOT/state/answers.env
CONFIGS_DIR=$STATE_DIR/configs
printf "HYSTERIA='%s'\nPROFILE='%s'\n" "$HYSTERIA" "$PROFILE" > "$ANSWERS"
cp "$ANSWERS" original
USE_SELFSTEAL=yes; DOMAIN=node.example.com
mkdir -p "$CONFIGS_DIR" "$HY_CERT"
printf 'old' > "$CONFIGS_DIR/profile"
printf '#!/usr/bin/env bash\nexit 0\n' > "$CERT_SYNC"; chmod +x "$CERT_SYNC"
cp "$CERT_SYNC" "$ROOT/bin/rw-backup.sh"
printf 'cert' > "$HY_CERT/fullchain.crt"; printf 'key' > "$HY_CERT/private.key"
ops_lock() { :; }
cat > "$ROOT/bin/rw-ufw.sh" <<'EOF'
hy2_ufw_enable() { return 23; }
hy2_ufw_disable() { return 24; }
EOF
cfg_run() { echo new > "$CONFIGS_DIR/profile"; touch called; [ "$FAIL" != generate ]; }
''' + command + r'''
rc=$?
[ "$rc" -ne 0 ] && [ -e called ] && cmp original "$ANSWERS" && grep -qx old "$CONFIGS_DIR/profile"
'''
                result = self.assert_shell(["env_quote", "sed_repl", "set_answer", "hy_change", command], body)
                self.assertIn("ERROR", result.stdout)

    def test_hy_only_and_legacy_refuse_blind_toggle(self):
        self.assert_shell(["hy_disable"], "PROFILE=hy2; HYSTERIA=yes; hy_disable", 1)
        self.assert_shell(["hy_enable"], "PROFILE=''; HYSTERIA=no; hy_enable", 1)

    def test_confirm_retries_and_fails_closed(self):
        self.assert_shell(["confirm"], r'''
confirm "test" n <<<'oops
да' || exit 80
! confirm "test" y </dev/null || exit 81
! confirm "test" n <<<"" || exit 82
! confirm "test" y <<<"нет"
''')

    def test_masked_config(self):
        result = self.assert_shell(["show_config"], r'''
ANSWERS=$ROOT/state/answers.env
printf 'SECRET_KEY=private123\nTG_TOKEN=private456\nTG_CHAT=private789\nNODE_PORT=1234\n' > "$ANSWERS"
show_config <<<1
''')
        self.assertNotIn("private", result.stdout)
        self.assertIn("NODE_PORT=1234", result.stdout)

    def test_doctor_propagates_healthcheck_failure(self):
        result = self.run_shell(["doctor"], r'''
printf '#!/usr/bin/env bash\necho "healthcheck report"\nexit 37\n' > "$ROOT/bin/rw-healthcheck.sh"
chmod +x "$ROOT/bin/rw-healthcheck.sh"
doctor
rc=$?
[ "$rc" = 37 ] || exit 80
''')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("healthcheck report", result.stdout)
        self.assertIn("ERROR", result.stdout)

    def test_logs_interrupt_not_reported_as_missing(self):
        for rc, expect_warn in ((0, False), (130, False), (143, False), (19, True)):
            with self.subTest(rc=rc):
                result = self.run_shell(["logs_node", "logs_caddy"],
                                        'docker() { return ' + str(rc) + '; }\nlogs_node\nlogs_caddy\n')
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                if expect_warn:
                    self.assertIn("WARN", result.stdout)
                else:
                    self.assertNotIn("WARN", result.stdout)

    def test_preset_cli_download_has_timeout(self):
        self.assert_shell([*PRESET_HELPERS, "cli"], PRESET_MOCK + r'''
cli preset shop || exit 80
grep -q -- '--max-time' "$ROOT/curl.args" || exit 81
grep -q -- '--connect-timeout' "$ROOT/curl.args" || exit 82
grep -qx 'TEMPLATE=shop' "$ROOT/answers.log" || exit 83
cmp "$TEST_PRESETS/shop/index.html" "$SELFSTEAL_DIR/html/index.html" || exit 84
grep -qx 'restart selfsteal' "$ROOT/docker.log"
''')

    def test_preset_cli_rejects_unsafe_or_unknown_name(self):
        self.assert_shell([*PRESET_HELPERS, "cli"], PRESET_MOCK + r'''
for key in ../evil unknown-template '*'; do
    ! cli preset "$key" || exit 80
done
[ ! -e "$ROOT/curl.args" ] && [ ! -e "$ROOT/answers.log" ] && [ ! -e "$ROOT/docker.log" ]
''')

    def test_help_lists_certsync(self):
        result = self.assert_shell(["cli"], "load_conf() { :; }\ncli --help\n")
        expected = ("status", "logs", "restart", "update", "doctor", "backup", "restore",
                    "alerts", "net", "configs", "keys", "ports", "hysteria", "dns",
                    "certsync", "swap", "preset", "check")
        for name in expected:
            with self.subTest(command=name):
                self.assertIn("nodego " + name, result.stdout)


if __name__ == "__main__":
    unittest.main()
