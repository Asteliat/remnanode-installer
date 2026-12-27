#!/usr/bin/env bash
# ============================================================================
# Remnanode Installer. Локальная подготовка, профиль панели и отдельная проверка клиента.
# Варианты установки и флаги доступны через --help.

set -euo pipefail

VERSION="2.0.0-rc.1"

REPO_OWNER="Asteliat"
REPO_NAME="remnanode-installer"
REPO_BRANCH="codex/installer-v2-rc"
RAW_BASE="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}"

NODE_DIR="/opt/remnanode"
SELFSTEAL_DIR="/opt/selfsteal"
STATE_DIR="/etc/remnawave-setup"
ANSWERS_FILE="$STATE_DIR/answers.env"
LOG_FILE="/var/log/remnawave-setup.log"
NODE_IMAGE="remnawave/node@sha256:3d5fde656a36920f53c5c080f2dc821df8318f453803b07c4e5242752a549d69"
CADDY_IMAGE="caddy@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0"
SWAP_SIZE="${SWAP_SIZE:-auto}"      # auto | off | 512M | 2G

# ------------------------------------------------------------------ defaults
PANEL_IP="${PANEL_IP:-}"
PANEL_PORT="${PANEL_PORT:-}"     # необязателен: только для проверки --panel-port (нода к панели не стучится)
NODE_PORT="${NODE_PORT:-2222}"
SECRET_KEY="${SECRET_KEY:-}"
CONNECT_PORT="${CONNECT_PORT:-}"    # один порт для xHTTP/gRPC/TCP (и UDP для Hysteria2)
HYSTERIA="${HYSTERIA:-}"            # yes = Hysteria2 (UDP на CONNECT_PORT)
USE_SELFSTEAL="${USE_SELFSTEAL:-yes}"
DOMAIN="${DOMAIN:-}"
SELFSTEAL_PORT="${SELFSTEAL_PORT:-9443}"
TEMPLATE="${TEMPLATE:-shop}"

# --- сеть -------------------------------------------------------------------
DUAL_IP="${DUAL_IP:-no}"        # yes = вход на IP1, выход через IP2
IP1="${IP1:-}"                  # основной IP (определяется автоматически)
IP2="${IP2:-}"                  # дополнительный/выходной IP

# --- дополнительные опции ---------------------------------------------------
USE_DNS="${USE_DNS:-no}"           # AdGuard DoT (блокировка рекламы)
AUTO_UPDATE="${AUTO_UPDATE:-no}"   # автообновление ноды через systemd-таймер
ALERTS="${ALERTS:-no}"              # алерты в Telegram
TG_TOKEN="${TG_TOKEN:-}"
TG_CHAT="${TG_CHAT:-}"

ASSUME_YES=false
SKIP_FIREWALL=false
USE_UFW=yes
REPAIR=false
SKIP_NETCHECK=false
UPGRADE_SYSTEM=false
SWAP_ONLY=false
DRY_RUN=false
MANAGER_ONLY=false
ADVANCED=false
LOG_ACTIVE=false
ASSET_DIR=""
PROFILE=""
PROFILE_FROM=""
CERT_DIR=""
CERT_SOURCE=none
TUNING=system
SWAP_EXPLICIT=false
SCHEMA=0
declare -A EXPLICIT=()
declare -A OLD=()

# Only accept the scalar format produced by env_quote. Never source imported state.
load_answers() {
    local row key raw value
    while IFS= read -r row || [ -n "$row" ]; do
        case "$row" in ''|\#*) continue ;; esac
        key="${row%%=*}"
        raw="${row#*=}"
        case "$key" in
            SCHEMA|PROFILE|PANEL_IP|PANEL_PORT|NODE_PORT|SECRET_KEY|CONNECT_PORT|HYSTERIA|USE_SELFSTEAL|DOMAIN|SELFSTEAL_PORT|TEMPLATE|DUAL_IP|IP1|IP2|USE_DNS|AUTO_UPDATE|SWAP_SIZE|ALERTS|TG_TOKEN|TG_CHAT|CERT_DIR|CERT_SOURCE|XHTTP_PORT|GRPC_PORT|TCP_PORT|USE_UFW) ;;
            *) continue ;;
        esac
        case "$raw" in
            \'*\') value="${raw:1:${#raw}-2}" ;;
            *[!a-zA-Z0-9._:/@+=-]*) echo "Невозможно прочитать сохранённое поле $key" >&2; return 1 ;;
            *) value="$raw" ;;
        esac
        [[ "$value" != *"'"* && "$value" != *'$'* && "$value" != *'`'* && "$value" != *\\* ]] || {
            echo "Небезопасный формат поля $key" >&2; return 1
        }
        OLD[$key]="$value"
        if [ "$RECONFIGURE" = false ]; then printf -v "$key" '%s' "$value"; fi
    done < "$ANSWERS_FILE"
}

RECONFIGURE=false
for _arg in "$@"; do
    case "$_arg" in --reconfigure) RECONFIGURE=true ;; esac
done
INITIAL_STATE=""
if [ -f "$ANSWERS_FILE" ] && [ -r "$ANSWERS_FILE" ]; then
    INITIAL_STATE="$(sha256sum "$ANSWERS_FILE")"
    load_answers
fi
if [ "$USE_UFW" = no ]; then SKIP_FIREWALL=true; fi
unset _arg

# --------------------------------------------------------------------- args
usage() {
    cat <<'USAGE'
Remnawave Node + Caddy selfsteal — установщик

Запуск:
  bash install.sh                 интерактивно
  bash install.sh --yes ...       неинтерактивно (флаги ниже)

Сначала выберите режим
  --profile xhttp        XHTTP REALITY по TCP (обычный вариант)
  --profile mixed        XHTTP REALITY и Hysteria2 на одном номере порта
  --profile hy2          Только Hysteria2 по UDP
  --profile grpc|tcp     Альтернативы XHTTP для совместимости
  --profile-from FILE    Активный JSON из панели для сохранения ключей при миграции
  --cert-dir DIR         Внешний fullchain.crt и private.key для HY2. Продление у владельца
  --secret-key-file FILE Прочитать ключ из защищённого файла, без вывода в терминал
  --dry-run              Показать план без изменений, ключ не требуется
  --manager-only         Обновить только инструменты управления существующей ноды
  --repair               Повторить установку даже при неизменных параметрах
  --advanced             Дополнительные вопросы о портах, DNS, сайте и расписании
  --tuning system|auto   Сохранить ОС или применить рекомендации для выделенного VPS
  --tune LIST            Вручную выбрать buffers,bbr,fq,mtu,conntrack через запятую
  --fakedns              Объяснение клиентского FakeDNS без изменения подписки

Основные флаги:
  --node-port PORT       порт ноды (внутренний API, по умолчанию 2222)
  --panel-ip IP          IP панели Remnawave (порт ноды откроется только ему)
  --panel-port PORT      необязательно: проверить доступность веб-порта панели
                         (нода к панели не подключается — только панель к ноде)
  --secret-key KEY       устаревший способ, используйте скрытый ввод или --secret-key-file
  --connect-port PORT    номер порта для выбранного режима, обычно 443
  --hysteria yes|no      совместимость со старой командой. Для новых установок выбирайте --profile
  --no-hysteria          не включать Hysteria2
  --selfsteal yes|no     разворачивать сайт-заглушку
  --no-selfsteal         не разворачивать сайт-заглушку (то же, что --selfsteal no)
  --domain DOMAIN        ваш домен для сайта или сертификата Hysteria2
  --selfsteal-port PORT  внутренний порт Caddy (9443)
  --template NAME        сайт-заглушка: shop (по умолчанию), studio, saas, docs,
                         blog, dashboard, restaurant, travel, forum, hosting
  --one-ip | --two-ip    схема сети (2 IP: клиенты входят на --ip1, нода выходит с --ip2)
  --dual-ip yes|no       схема сети (yes = вход на IP1, выход через IP2)
  --ip1 IP               IP для входа (по умолчанию — автоопределённый IP сервера;
                         можно указать докупленный адрес)
  --ip2 IP               IP для выхода в интернет (для схемы с двумя IP)
  --dns yes|no           DNS-фильтр AdGuard (на новой ноде выключен)
  --no-dns               без DNS-фильтра AdGuard (то же, что --dns no)
  --autoupdate yes|no    автоматические обновления (на новой ноде выключены)
  --no-autoupdate        без автообновления ноды (то же, что --autoupdate no)
  --alerts yes|no        алерты в Telegram (плюс --tg-token и --tg-chat)
  --no-alerts            без алертов в Telegram (то же, что --alerts no)
  --swap-size auto|off|1024M|2G   размер swap (auto — подбор под сервер)
  --swap-only            только swap: показать состояние, при необходимости
                         пересоздать и выйти; docker, Caddy, конфиги и
                         firewall не трогает (для уже установленной ноды)
  --upgrade-system       обновить все пакеты ОС (может перезапустить чужие службы)
  --skip-tuning          оставить настройки ядра, без --swap-size сохранить swap
  --skip-firewall        оставить управление UFW администратору (выбор сохранится)
  --firewall             включить управление UFW установщиком
  --skip-netcheck        не проверять сеть и DNS перед установкой
  --reconfigure          игнорировать сохранённые ответы
  --yes                  без вопросов (нужны флаги)
  -h, --help             эта справка
  -v, --version          версия

  Устаревшие флаги --xhttp-port / --grpc-port / --tcp-port (раньше было три
  отдельных порта) принимаются и задают общий --connect-port.
  Готовый JSON импортируется в Config Profile. Проверка клиента выполняется отдельно.

Примеры
  bash install.sh --dry-run --yes --panel-ip 192.0.2.10 --domain vpn.example.com
  bash install.sh --profile mixed --secret-key-file /root/node.key
USAGE
}

while [[ $# -gt 0 ]]; do
    EXPLICIT["$1"]=1
    case "$1" in
        --profile) PROFILE="${2:?}"; shift ;;
        --profile-from) PROFILE_FROM="${2:?}"; shift ;;
        --cert-dir) CERT_DIR="${2:?}"; shift ;;
        --secret-key-file)
            [ -r "${2:?}" ] || { echo "Не удаётся прочитать ключ" >&2; exit 1; }
            SECRET_KEY="$(cat -- "$2")"; shift ;;
        --dry-run) DRY_RUN=true ;;
        --manager-only) MANAGER_ONLY=true ;;
        --repair) REPAIR=true ;;
        --advanced) ADVANCED=true ;;
        --tuning) TUNING="${2:?}"; shift ;;
        --tune) TUNING="manual:${2:?}"; shift ;;
        --fakedns)
            cat <<'HELP_DNS'
FakeDNS работает в клиенте. Приложение получает временный IP, а ядро
восстанавливает домен до отправки трафика. DNS VPS остаётся отдельной настройкой.
Читайте docs/FAKEDNS.md или запустите nodego fakedns. Не добавляйте fakedns
в поле с IP-адресом DNS. Проверяйте сначала одну тестовую подписку.
HELP_DNS
            exit 0 ;;
        --yes|-y)          ASSUME_YES=true ;;
        --reconfigure)     : ;;   # учтён на этапе пред-сканирования аргументов
        --skip-tuning)     TUNING=system ;;
        --upgrade-system)  UPGRADE_SYSTEM=true ;;
        --swap-size)       SWAP_EXPLICIT=true; SWAP_SIZE="${2:?}"; shift ;;
        --swap-only)       SWAP_ONLY=true ;;
        --skip-firewall)   SKIP_FIREWALL=true; USE_UFW=no ;;
        --firewall)        SKIP_FIREWALL=false; USE_UFW=yes ;;
        --skip-netcheck)   SKIP_NETCHECK=true ;;
        --panel-ip)        PANEL_IP="${2:?}"; shift ;;
        --panel-port)      PANEL_PORT="${2-}"; shift || true ;;
        --node-port)       NODE_PORT="${2:?}"; shift ;;
        --secret-key)      SECRET_KEY="${2:?}"; shift ;;
        --connect-port)    CONNECT_PORT="${2:?}"; shift ;;
        --hysteria)        HYSTERIA="${2:?}"; shift ;;
        --no-hysteria)     HYSTERIA="no" ;;
        # старые флаги: три порта → один общий (первый непустой)
        --xhttp-port|--grpc-port|--tcp-port)
            if [ -n "${2:-}" ] && [ -z "$CONNECT_PORT" ]; then CONNECT_PORT="$2"; fi
            shift || true ;;
        --selfsteal)       USE_SELFSTEAL="${2:?}"; shift ;;
        --no-selfsteal)    USE_SELFSTEAL="no" ;;
        --domain)          DOMAIN="${2:?}"; shift ;;
        --selfsteal-port)  SELFSTEAL_PORT="${2:?}"; shift ;;
        --template)        TEMPLATE="${2:?}"; shift ;;
        --port)            NODE_PORT="${2:?}"; shift ;;
        --dual-ip)         DUAL_IP="${2:?}"; shift ;;
        --two-ip)          DUAL_IP="yes" ;;
        --one-ip)          DUAL_IP="no" ;;
        --ip2)             IP2="${2:?}"; DUAL_IP="yes"; shift ;;
        --ip1)             IP1="${2:?}"; shift ;;
        --dns)             USE_DNS="${2:?}"; shift ;;
        --no-dns)          USE_DNS="no" ;;
        --autoupdate)      AUTO_UPDATE="${2:?}"; shift ;;
        --no-autoupdate)   AUTO_UPDATE="no" ;;
        --alerts)          ALERTS="${2:?}"; shift ;;
        --no-alerts)       ALERTS="no" ;;
        --tg-token)        TG_TOKEN="${2:?}"; ALERTS="yes"; shift ;;
        --tg-chat)         TG_CHAT="${2:?}"; ALERTS="yes"; shift ;;
        -v|--version)      echo "remnawave node installer v$VERSION"; exit 0 ;;
        -h|--help)         usage; exit 0 ;;
        *) echo "Неизвестный параметр: $1 (см. --help)" >&2; exit 1 ;;
    esac
    if [ $# -gt 0 ]; then shift; fi
done

# ---- нормализация булевых флагов (yes/no/true/да ...) ----------------------
norm_yn() { case "${1,,}" in yes|y|да|д|true|1|on) echo yes ;; *) echo no ;; esac; }

# Значение для answers.env/alerts.env: файлы читаются через `.`, поэтому
# одинарные кавычки и переводы строк обязаны пережить запись и чтение.
# Апостроф экранируется в стиле '\''; перевод строки — через $'...'.
env_quote() {
    local val="${1-}"
    case "$val" in
        *$'\n'*|*$'\r'*) printf '%q' "$val"; return 0 ;;
    esac
    printf "'%s'" "${val//\'/\'\\\'\'}"
}
USE_SELFSTEAL="$(norm_yn "$USE_SELFSTEAL")"
DUAL_IP="$(norm_yn "$DUAL_IP")"
USE_DNS="$(norm_yn "$USE_DNS")"
AUTO_UPDATE="$(norm_yn "$AUTO_UPDATE")"
ALERTS="$(norm_yn "$ALERTS")"

# ---- один порт вместо трёх: читаем и старые answers.env, и старые флаги -----
if [ -z "${CONNECT_PORT:-}" ]; then
    for _legacy_port in "${XHTTP_PORT:-}" "${GRPC_PORT:-}" "${TCP_PORT:-}"; do
        if [ -n "$_legacy_port" ]; then CONNECT_PORT="$_legacy_port"; break; fi
    done
    unset _legacy_port 2>/dev/null || true
fi
CONNECT_PORT="${CONNECT_PORT:-443}"
HYSTERIA="$(norm_yn "${HYSTERIA:-no}")"

# ------------------------------------------------------------------ helpers
if [ -t 1 ]; then
    C_RED=$'\033[1;31m'; C_GRN=$'\033[1;32m'; C_YEL=$'\033[1;33m'
    C_BLU=$'\033[1;34m'; C_DIM=$'\033[0;37m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
    C_RED=''; C_GRN=''; C_YEL=''; C_BLU=''; C_DIM=''; C_BLD=''; C_OFF=''
fi

log()  { [ "$LOG_ACTIVE" = true ] || return 0; echo "[$(date '+%F %T')] $*" >> "$LOG_FILE" 2>/dev/null || true; }
say()  { echo -e "$*"; log "$(echo -e "$*" | sed 's/\x1b\[[0-9;]*m//g')"; }
hdr()  { echo; say "${C_BLU}=== $* ===${C_OFF}"; stage_tip "$*"; }
ok()   { say "  ${C_GRN}[ok]${C_OFF} $*"; }
warn() { say "  ${C_YEL}[!!]${C_OFF} $*"; }
err()  { say "  ${C_RED}[xx]${C_OFF} $*"; }
note() { say "  ${C_DIM}$*${C_OFF}"; }
die()  { err "$*"; exit 1; }

is_port() { [[ "${1:-}" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

is_ipv4() {
    local ip="${1%/*}"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local o
    IFS='.' read -r -a o <<< "$ip"
    for x in "${o[@]}"; do [ "$x" -le 255 ] || return 1; done
    return 0
}

# Строгий host-IP: без маски, ведущих нулей, 0.0.0.0 и 255.255.255.255.
# is_ipv4 выше допускает CIDR (нужен для ufw), но IP2 идёт в net.env и в
# `ip addr add "$IP2/32"` — «1.2.3.4/24», «010.0.0.1» и 0.0.0.0 ломают юнит молча.
is_host_ipv4() {
    local ip="${1:-}" o x
    [[ "$ip" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
    IFS='.' read -r -a o <<< "$ip"
    for x in "${o[@]}"; do [ "$x" -le 255 ] || return 1; done
    case "$ip" in
        0.0.0.0|255.255.255.255) return 1 ;;
    esac
    return 0
}

is_domain() { [[ "${1:-}" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]; }

# SECRET_KEY пишется в answers.env (через env_quote) и в /opt/remnanode/.env
# без кавычек. Пробел, #, $ и \ ломают .env ноды, апостроф/перевод строки —
# нечитаемый при source answers.env (у старых версий). Такой ключ отвергаем
# до записи: иначе повторный запуск и nodego падают на нечитаемом файле.
secret_key_valid() {
    case "${1:-}" in
        ''|*"'"*|*[[:space:]]*|*'"'*|*[\\]*|*' '*|*'#'*|*'$'*) return 1 ;;
    esac
    return 0
}

detect_primary_ip() {
    ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' || true
}

# "2G" / "512M" / "1024" → мегабайты; "auto"/"off" → пустая строка
to_mb() {
    local v="${1:-}" n=""
    case "${v,,}" in
        ''|auto|off|no|none|0) echo ""; return 0 ;;
        *g) n="${v%[Gg]}" ;;
        *m) n="${v%[Mm]}" ;;
        *[!0-9]*) echo ""; return 0 ;;
        *) echo "$v"; return 0 ;;
    esac
    # Числовая часть — только целое: «1.5G», «0.5g», «G», «abcG», «1,5G» —
    # мусор, а не размер. Иначе $(( )) роняет установщик посреди раздела 5.
    case "$n" in
        ''|*[!0-9]*) echo ""; return 0 ;;
    esac
    case "${v,,}" in
        *g) echo $(( n * 1024 )) ;;
        *)  echo "$n" ;;
    esac
}

# Подбор размера swap: RAM + свободный диск.
#   <=512 МБ RAM  → 1 ГБ (маленькому VPS нужен запас)
#   <=8 ГБ RAM    → 2 ГБ (типовой VPS: страховка от OOM, не более)
#   >8 ГБ RAM     → 1 ГБ (только аварийный запас)
# Дополнительно: не больше 20% свободного диска, не меньше 512 МБ,
# и совсем не создаём, если свободно меньше 1 ГБ.
detect_swap_mb() {
    local ram="${1:-1024}" free="${2:-0}" mb max_disk
    if [ "$ram" -le 512 ]; then
        mb=1024
    elif [ "$ram" -le 8192 ]; then
        mb=2048
    else
        mb=1024
    fi
    max_disk=$(( free / 5 ))
    max_disk=$(( max_disk / 256 * 256 ))   # округляем вниз до 256 МБ
    if [ "$mb" -gt "$max_disk" ]; then mb="$max_disk"; fi
    if [ "$mb" -gt 4096 ]; then mb=4096; fi
    if [ "$free" -lt 1024 ]; then
        mb=0
    elif [ "$mb" -lt 512 ]; then
        mb=512
    fi
    echo "$mb"
}

# Пояснение к рекомендации: откуда взялось число (показывается в консоли).
swap_hint() {
    local ram="${1:-0}" free="${2:-0}" base cap
    case "$ram"  in ''|*[!0-9]*) ram=0 ;; esac
    case "$free" in ''|*[!0-9]*) free=0 ;; esac
    if [ "$free" -lt 1024 ]; then
        echo "на диске свободно меньше 1 ГБ"
        return 0
    fi
    if [ "$ram" -le 512 ]; then base=1024
    elif [ "$ram" -le 8192 ]; then base=2048
    else base=1024
    fi
    cap=$(( free / 5 / 256 * 256 ))
    if [ "$base" -gt "$cap" ]; then
        echo "RAM ${ram} МБ → ${base} МБ, но диск режет до 20% от ${free} МБ (${cap} МБ)"
    elif [ "$ram" -le 512 ]; then
        echo "RAM ${ram} МБ (≤ 512) → запас 1 ГБ"
    elif [ "$ram" -le 8192 ]; then
        echo "RAM ${ram} МБ (1–8 ГБ) → страховка от OOM, 2 ГБ"
    else
        echo "RAM ${ram} МБ (> 8 ГБ) → аварийный запас 1 ГБ"
    fi
}

# Создать swap-файл нужного размера (без включения): fallocate, при неудаче dd.
swap_format() { # swap_format FILE SIZE_MB
    local f="$1" mb="$2"
    rm -f "$f" 2>/dev/null || true
    if ! fallocate -l "${mb}M" "$f" 2>/dev/null; then
        if ! dd if=/dev/zero of="$f" bs=1M count="$mb" status=none 2>/dev/null; then
            dd if=/dev/zero of="$f" bs=1M count="$mb" 2>/dev/null || {
                rm -f "$f" 2>/dev/null || true
                return 1
            }
        fi
    fi
    chmod 600 "$f" 2>/dev/null || true
    mkswap "$f" >/dev/null 2>&1 || return 1
    return 0
}

fstab_swap_ensure() { # строка для swap-файла в /etc/fstab
    local f="$1"
    grep -q "^[[:space:]]*${f}[[:space:]]" /etc/fstab 2>/dev/null && return 0
    printf '%s none swap sw 0 0\n' "$f" >> /etc/fstab
}

fstab_swap_drop() { # убрать строку прежнего swap из /etc/fstab
    local f="$1"
    [ -n "$f" ] || return 0
    [ -f /etc/fstab ] || return 0
    grep -q "^[[:space:]]*${f}[[:space:]]" /etc/fstab 2>/dev/null || return 0
    backup /etc/fstab
    sed -i "\|^[[:space:]]*${f}[[:space:]]|d" /etc/fstab
}

# --- swap ---------------------------------------------------------------
# Пересоздание swap по характеристикам сервера. Функция нужна дважды: в
# основном потоке (раздел «Тюнинг системы») и в режиме --swap-only — чтобы
# не держать две копии логики с проверками безопасности.
swap_section() {
    # RAM и диск читаем из /proc/meminfo и df: free/swapon из procps на
    # минимальном образе может отсутствовать, а /proc есть всегда.
    # Главное отличие от прежней версии: показываем и учитываем swap, который уже
    # включён провайдером (типовая картинка VPS — /swapfile или /swap.img на
    # 512 МБ). Раньше такой swap молча оставляли, и «на любом сервере выходило
    # 512 МБ», хотя рекомендация была другой.
    RAM_MB="$(awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || true)"
    RAM_MB="${RAM_MB:-1024}"
    FREE_MB="$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}')"
    FREE_MB="${FREE_MB:-0}"
    REC_SWAP="$(detect_swap_mb "$RAM_MB" "$FREE_MB")"

    _swapinfo="$(awk '/^SwapTotal:/{t=int($2/1024)} /^SwapFree:/{f=int($2/1024)} END{printf "%d %d", t+0, t-f}' /proc/meminfo 2>/dev/null || true)"
    CUR_SWAP_MB="${_swapinfo%% *}"
    SWAP_USED_MB="${_swapinfo##* }"
    unset _swapinfo 2>/dev/null || true
    case "$CUR_SWAP_MB" in ''|*[!0-9]*) CUR_SWAP_MB=0 ;; esac
    case "$SWAP_USED_MB" in ''|*[!0-9]*) SWAP_USED_MB=0 ;; esac
    SWAP_DEV="$(swapon --show=NAME --noheadings 2>/dev/null | awk 'NF{print $1; exit}' || true)"

    if [ "$CUR_SWAP_MB" -gt 0 ]; then
        say "  RAM: ${RAM_MB} МБ · диск: свободно ${FREE_MB} МБ · swap: включён ${CUR_SWAP_MB} МБ (${SWAP_DEV:-?}, занято ${SWAP_USED_MB} МБ)"
    else
        say "  RAM: ${RAM_MB} МБ · диск: свободно ${FREE_MB} МБ · swap: не включён"
    fi
    if [ "$REC_SWAP" -gt 0 ]; then
        say "  рекомендация для этого сервера: ${REC_SWAP} МБ — $(swap_hint "$RAM_MB" "$FREE_MB")"
    else
        warn "  рекомендация для этого сервера: swap не создавать — $(swap_hint "$RAM_MB" "$FREE_MB")"
    fi

    # ---- сколько ставить -------------------------------------------------
    SWAP_TARGET=""
    SWAP_AUTO_CHOICE=false
    case "${SWAP_SIZE,,}" in
        auto|'')
            SWAP_TARGET="$REC_SWAP"
            SWAP_AUTO_CHOICE=true
            if [ "$ASSUME_YES" = false ]; then
                # В подсказке стоит само число, поэтому Enter = ровно то, что
                # написано в «рекомендация», без «угадай, что будет».
                _swap_def="$REC_SWAP"
                [ "${_swap_def:-0}" -eq 0 ] && _swap_def="off"
                while :; do
                    swap_choice=""
                    ask swap_choice "Размер swap (1024M / 2G / off; Enter — рекомендация)" "$_swap_def"
                    case "${swap_choice,,}" in
                        ''|auto|да|д|yes|y|on)
                            SWAP_TARGET="$REC_SWAP"; SWAP_AUTO_CHOICE=true; break ;;
                        off|no|none|0|нет|н)
                            SWAP_TARGET=0; SWAP_AUTO_CHOICE=false; break ;;
                        *)
                            _mb="$(to_mb "$swap_choice")"
                            case "${_mb:-x}" in
                                ''|*[!0-9]*)
                                    warn "не понял «$swap_choice» — напишите размер: 1024M, 2G или off"
                                    continue ;;
                            esac
                            if [ "$_mb" -lt 128 ]; then
                                warn "меньше 128 МБ swap не делаю — 1024M, 2G или off"
                                continue
                            fi
                            SWAP_TARGET="$_mb"
                            [ "$_mb" -eq "$REC_SWAP" ] || SWAP_AUTO_CHOICE=false
                            break ;;
                    esac
                done
                unset _swap_def _mb 2>/dev/null || true
            fi
            ;;
        off|no|none|0)
            SWAP_TARGET=0
            ;;
        *)
            SWAP_TARGET="$(to_mb "$SWAP_SIZE")"
            if ! [[ "${SWAP_TARGET:-}" =~ ^[0-9]+$ ]] || [ "${SWAP_TARGET:-0}" -lt 128 ]; then
                warn "некорректный --swap-size «$SWAP_SIZE» — беру рекомендацию ${REC_SWAP} МБ"
                SWAP_TARGET="$REC_SWAP"
                SWAP_AUTO_CHOICE=true
            fi
            ;;
    esac

    # ---- применяем -------------------------------------------------------
    SWAP_APPLIED_MB="$CUR_SWAP_MB"
    _swap_is_file=true
    case "$SWAP_DEV" in
        /dev/*) _swap_is_file=false ;;   # swap на разделе — не трогаем
    esac

    if [ "${SWAP_TARGET:-0}" -eq 0 ]; then
        if [ "$CUR_SWAP_MB" -gt 0 ]; then
            note "swap не трогаю: уже включён ${CUR_SWAP_MB} МБ${SWAP_DEV:+ ($SWAP_DEV)}"
        else
            warn "Swap не создаётся (мало места или выключено вручную)"
        fi
    elif [ "$CUR_SWAP_MB" -gt 0 ] && [ "$CUR_SWAP_MB" -eq "$SWAP_TARGET" ]; then
        ok "Swap ${SWAP_TARGET} МБ уже включён — как и планировалось"
    else
        _do_swap=true
        if [ "$CUR_SWAP_MB" -gt 0 ]; then
            if [ "$_swap_is_file" = false ]; then
                _do_swap=false
                warn "swap на разделе ${SWAP_DEV:-?} — разделы не трогаю (нужно ${SWAP_TARGET} МБ)"
            else
                # swapoff возвращает занятое в RAM, поэтому решение не «сколько
                # процентов занято», а «хватит ли памяти это принять». Прежнее
                # правило «больше 20% — не трогаем» ложно срабатывало на
                # провайдерских 512 МБ: 110 МБ занято = 21%, а вернуть их в 2 ГБ
                # RAM безопасно.
                _avail_mb="$(awk '/^MemAvailable:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || true)"
                case "$_avail_mb" in ''|*[!0-9]*) _avail_mb=0 ;; esac
                if [ "$SWAP_USED_MB" -gt 1024 ] || [ $(( _avail_mb - SWAP_USED_MB )) -lt 128 ]; then
                    _do_swap=false
                    warn "в swap занято ${SWAP_USED_MB} МБ, доступно RAM ${_avail_mb} МБ — swapoff рискован, не пересоздаю (нужно ${SWAP_TARGET} МБ)"
                elif [ "$ASSUME_YES" = false ]; then
                    say "  сейчас: swap ${CUR_SWAP_MB} МБ (${SWAP_DEV:-?}), занято ${SWAP_USED_MB} МБ"
                    say "  по плану: swap ${SWAP_TARGET} МБ"
                    SWAP_RESIZE=""
                    ask_yesno SWAP_RESIZE "Пересоздать swap под размер сервера?" n
                    [ "$SWAP_RESIZE" = "no" ] && _do_swap=false
                fi
                unset _avail_mb 2>/dev/null || true
            fi
        fi

        if [ "$_do_swap" = true ]; then
            _swap_tmp="/swapfile.new"
            _ok_swap=false
            _file_mb=0
            [ -f /swapfile ] && _file_mb=$(( $(stat -c %s /swapfile 2>/dev/null || echo 0) / 1048576 ))
            if [ "$CUR_SWAP_MB" -eq 0 ] && [ "$_file_mb" -eq "$SWAP_TARGET" ]; then
                # уже нужного размера и не включён — только переформатировать
                chmod 600 /swapfile 2>/dev/null || true
                mkswap /swapfile >/dev/null 2>&1 || true
                _ok_swap=true
            elif ! swap_format "$_swap_tmp" "$SWAP_TARGET"; then
                warn "не удалось подготовить swap-файл ${SWAP_TARGET} МБ — оставляю как есть"
            elif [ "$CUR_SWAP_MB" -gt 0 ] && ! swapoff "$SWAP_DEV" 2>/dev/null; then
                rm -f "$_swap_tmp" 2>/dev/null || true
                warn "swapoff ${SWAP_DEV:-?} не удался — swap оставляю прежним"
            else
                if [ "$CUR_SWAP_MB" -gt 0 ]; then
                    case "$SWAP_DEV" in
                        /swapfile|/swap.img|/swap) rm -f "$SWAP_DEV" 2>/dev/null || true ;;
                    esac
                    fstab_swap_drop "$SWAP_DEV"
                fi
                mv -f "$_swap_tmp" /swapfile 2>/dev/null || \
                    cp -f "$_swap_tmp" /swapfile 2>/dev/null || true
                rm -f "$_swap_tmp" 2>/dev/null || true
                chmod 600 /swapfile 2>/dev/null || true
                _ok_swap=true
            fi

            if [ "$_ok_swap" = true ]; then
                if swapon /swapfile 2>/dev/null; then
                    fstab_swap_ensure /swapfile
                    SWAP_APPLIED_MB="$SWAP_TARGET"
                    if [ "$CUR_SWAP_MB" -gt 0 ]; then
                        ok "Swap пересоздан: ${CUR_SWAP_MB} МБ → ${SWAP_TARGET} МБ (закреплён в /etc/fstab)"
                    else
                        ok "Swap ${SWAP_TARGET} МБ создан и закреплён в /etc/fstab (RAM ${RAM_MB} МБ, диск ${FREE_MB} МБ)"
                    fi
                else
                    warn "swapon не сработал — swap выключен, включите вручную: swapon /swapfile"
                fi
            fi
            unset _swap_tmp _file_mb _ok_swap 2>/dev/null || true
        fi
    fi
    unset _swap_is_file _do_swap 2>/dev/null || true

    # В /etc/fstab поменялась строка swap — systemd мог сгенерировать .swap-юнит
    # от прежней записи, перечитываем (в режиме --swap-only это единственное
    # место, где случается daemon-reload).
    systemctl daemon-reload 2>/dev/null || true

    # Запоминаем выбор для повторного запуска: auto остаётся auto (при следующем
    # запуске размер пересчитается под сервер), явный размер — как есть.
    if [ -f "$ANSWERS_FILE" ]; then
        if [ "$SWAP_AUTO_CHOICE" = true ]; then
            SWAP_REC="auto"
        elif [ "${SWAP_APPLIED_MB:-0}" -gt 0 ]; then
            SWAP_REC="${SWAP_APPLIED_MB}M"
        else
            SWAP_REC="off"
        fi
        sed -i '/^SWAP_SIZE=/d' "$ANSWERS_FILE"
        printf "SWAP_SIZE='%s'\n" "$SWAP_REC" >> "$ANSWERS_FILE"
    fi
}

ask() { # ask VAR "текст" "дефолт"
    local __var="$1" __prompt="$2" __def="${3:-}" __val=""
    if [ "$ASSUME_YES" = true ]; then
        [ -n "${!__var:-}" ] || die "Заполните параметр $__var в командной строке."
        return 0
    fi
    if [ -n "$__def" ]; then
        read -r -p "$(echo -e "${C_BLD}${__prompt}${C_OFF} [${__def}]: ")" __val || die "Ввод завершён. Операция отменена."
        [ -z "$__val" ] && __val="$__def"
    else
        read -r -p "$(echo -e "${C_BLD}${__prompt}${C_OFF}: ")" __val || die "Ввод завершён. Операция отменена."
    fi
    printf -v "$__var" '%s' "${__val%$'\r'}"
}

ask_yesno() { # ask_yesno VAR "текст" default(y/n)
    local __var="$1" __prompt="$2" __def="${3:-y}" __val="" __hint
    if [ "$ASSUME_YES" = true ] && [ -n "${!__var:-}" ]; then return 0; fi
    case "${__def,,}" in
        y|yes|да|д|1|true|on) __def=y ;;
        *) __def=n ;;
    esac
    if [ "$__def" = "y" ]; then __hint="Y/n"; else __hint="y/N"; fi
    while true; do
        read -r -p "$(echo -e "${C_BLD}${__prompt}${C_OFF} [${__hint}]: ")" __val || die "Ввод завершён. Операция отменена."
        __val="${__val%$'\r'}"
        __val="${__val:-$__def}"
        case "${__val,,}" in
            y|yes|д|да|Д|Да|ДА) printf -v "$__var" '%s' "yes"; return 0 ;;
            n|no|н|нет|Н|Нет|НЕТ) printf -v "$__var" '%s' "no"; return 0 ;;
            *) warn "Введите Y для согласия или n для отказа." ;;
        esac
    done
}

confirm_install() {
    [ "$ASSUME_YES" = true ] && return 0
    local confirmed=""
    ask_yesno confirmed "Применить перечисленные изменения?" n
    [ "$confirmed" = yes ] || die "Отменено. Настройки не изменены."
}

backup() {
    local f="$1"
    [ -e "$f" ] || return 0
    cp -a "$f" "${f}.bak.$(date +%Y%m%d-%H%M%S)" || die "Не удалось создать копию $f"
}

fetch() { # fetch URL DEST
    local url="$1" dest="$2"
    # --max-time: без него загрузка шаблона/скрипта может висеть бесконечно.
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 "$url" -o "$dest"
}

compose() { docker compose "$@"; }

# Проверяем API, а не клиентские inbound'ы: их панель ещё могла не прислать.
wait_service() { # контейнер, TCP-порт, число попыток
    local container="$1" port="$2" attempts="${3:-30}" n=0 good=0
    while [ "$n" -lt "$attempts" ]; do
        if [ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null || true)" = true ] \
            && ss -tlnH "sport = :$port" 2>/dev/null | grep -q . \
            && check_port_owner "$port" "$container"; then
            good=$((good + 1))
            [ "$good" -ge 3 ] && return 0
        else
            good=0
        fi
        n=$((n + 1))
        sleep 2
    done
    return 1
}

# Разрешаем занятый порт только при доказанном владельце из нашего контейнера.
check_port_owner() { # порт, контейнер, протокол, адрес привязки
    local port="$1" container="$2" protocol="${3:-tcp}" bind="${4:-0.0.0.0}"
    local listeners pids pid owners="" listener addr flags
    case "$protocol" in tcp) flags=-tlnpH ;; udp) flags=-ulnpH ;; *) return 1 ;; esac
    listeners="$(ss "$flags" "sport = :$port" 2>/dev/null)" || return 1
    [ -n "$listeners" ] || return 0
    while IFS= read -r listener; do
        # Разные явные IPv4 не пересекаются. Не делаем предположений о v6only.
        read -r _ _ _ addr _ <<< "$listener"
        addr="${addr%:*}"
        if [ "$bind" != 0.0.0.0 ] && [[ "$addr" =~ ^[0-9.]+$ ]] \
            && [ "$addr" != 0.0.0.0 ] && [ "$addr" != "$bind" ]; then
            continue
        fi
        if [ -z "$owners" ]; then
            owners="$(docker top "$container" -eo pid 2>/dev/null | awk 'NR>1 {print $1}')" || return 1
        fi
        pids="$(grep -oE 'pid=[0-9]+' <<< "$listener" | cut -d= -f2)" || return 1
        [ -n "$pids" ] || return 1
        for pid in $pids; do
            grep -qx "$pid" <<< "$owners" || return 1
        done
    done <<< "$listeners"
}

snapshot_node() {
    NODE_SNAPSHOT="$(mktemp -d "$NODE_DIR/.install-backup.XXXXXXXX")" || return 1
    chmod 700 "$NODE_SNAPSHOT"
    local name
    for name in .env docker-compose.yml; do
        if [ -e "$NODE_DIR/$name" ]; then
            cp -a "$NODE_DIR/$name" "$NODE_SNAPSHOT/$name" || return 1
        fi
    done
    NODE_OLD_IMAGE="$(docker inspect -f '{{.Image}}' remnanode 2>/dev/null || true)"
    NODE_OLD_REF="$(docker inspect -f '{{.Config.Image}}' remnanode 2>/dev/null || true)"
    if [ -n "$NODE_OLD_IMAGE" ]; then
        docker tag "$NODE_OLD_IMAGE" remnawave/node:installer-rollback || return 1
    fi
}

rollback_node() {
    local name old_port
    # На новой установке нечего восстанавливать; оставляем файлы для диагностики.
    [ -f "$NODE_SNAPSHOT/docker-compose.yml" ] || return 0
    for name in .env docker-compose.yml; do
        if [ -e "$NODE_SNAPSHOT/$name" ]; then
            cp -a "$NODE_SNAPSHOT/$name" "$NODE_DIR/$name" || return 1
        fi
    done
    [ -n "$NODE_OLD_IMAGE" ] || return 1
    printf 'services:\n  remnanode:\n    image: %s\n' "$NODE_OLD_IMAGE" > "$NODE_SNAPSHOT/rollback.yml" || return 1
    ( cd "$NODE_DIR" && compose -f docker-compose.yml -f "$NODE_SNAPSHOT/rollback.yml" up -d --pull never remnanode ) || return 1
    old_port="$(sed -n 's/^NODE_PORT=//p' "$NODE_DIR/.env" | tr -d '\"\047\r' | head -n1)"
    wait_service remnanode "$old_port" || return 1
    case "$NODE_OLD_REF" in
        ''|*@*|sha256:*) : ;;
        *) docker tag "$NODE_OLD_IMAGE" "$NODE_OLD_REF" || return 1 ;;
    esac
}

start_node() {
    (
        cd "$NODE_DIR" || exit 1
        if ! docker inspect remnanode >/dev/null 2>&1; then compose pull -q || warn "образ не скачался — пробую локальный"; fi
        compose up -d || exit 1
    ) || return 1
    wait_service remnanode "$NODE_PORT"
}

start_caddy() {
    local old_image rollback
    # Одноразовый контейнер видит актуальные bind-mount, не старый inode.
    (
        cd "$SELFSTEAL_DIR" || exit 1
        compose config -q || exit 1
        compose run --rm --no-deps --entrypoint caddy caddy validate \
            --config /etc/caddy/Caddyfile --adapter caddyfile
    ) || return 1
    old_image="$(docker inspect -f '{{.Image}}' selfsteal 2>/dev/null || true)"
    if ( cd "$SELFSTEAL_DIR" && compose up -d ) && wait_service selfsteal "$SELFSTEAL_PORT"; then
        return 0
    fi
    if [ -n "$old_image" ]; then
        rollback="$(mktemp "$SELFSTEAL_DIR/.rollback.XXXXXX.yml")" || return 1
        printf 'services:\n  caddy:\n    image: %s\n' "$old_image" > "$rollback" || return 1
        if ( cd "$SELFSTEAL_DIR" && compose -f docker-compose.yml -f "$rollback" up -d --pull never caddy ) \
            && wait_service selfsteal "$SELFSTEAL_PORT"; then
            warn "Восстановлен прежний образ Caddy; текущая установка завершится ошибкой."
            rm -f "$rollback"
        else
            warn "Откат Caddy не прошёл проверку; override сохранён: $rollback"
        fi
    fi
    return 1
}

# UFW аддитивен: узкое правило не отменяет прежние широкие разрешения.
check_api_firewall() {
    local rules sshports status
    # UFW может быть активен с «default allow incoming»: широких правил нет,
    # а API всё равно открыт всему интернету. Политику проверяем отдельно.
    UFW_ACTIVE=no
    status="$(LC_ALL=C ufw status verbose 2>/dev/null)" || return 1
    if grep -q '^Status: active' <<< "$status"; then
        UFW_ACTIVE=yes
        if ! grep -qE '^Default: deny \(incoming\)' <<< "$status"; then
            warn "UFW: для API требуется политика deny incoming."
            return 1
        fi
    elif ! grep -q '^Status: inactive' <<< "$status" || ! grep -qE '^DEFAULT_INPUT_POLICY="?DROP"?$' /etc/default/ufw 2>/dev/null; then
        warn "Не удалось подтвердить DROP для входящих до включения UFW."
        return 1
    fi
    if [ -e /proc/net/if_inet6 ] && ! grep -qE '^IPV6="?yes"?$' /etc/default/ufw 2>/dev/null; then
        warn "IPv6 доступен, но UFW не защищает IPv6. Проверьте IPV6=yes."
        return 1
    fi
    rules="$(LC_ALL=C ufw show added)" || return 1
    # OpenSSH часто уже разрешён на VPS; доверяем не имени, а портам профиля.
    sshports="$(LC_ALL=C ufw app info OpenSSH 2>/dev/null | awk '/^Ports?:/ {found=1; next} found && NF {gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print; exit}' || true)"
    if ! awk -v port="$NODE_PORT" -v panel="${PANEL_IP%/32}" -v sshports="$sshports" '
        /^ufw (allow|limit) / {
            sub(/ comment .*/, "")
            if ($3=="out" || / proto udp( |$)/ || $3 ~ /\/udp$/) next
            if (index($0, "from " panel " to ") || index($0, "from " panel "/32 to ")) next
            dest=$3
            if (dest=="OpenSSH") dest=sshports
            to=0
            for (i=3;i<=NF;i++) {
                if ($i=="to") to=1
                if (to && $i=="port") dest=$(i+1)
            }
            sub(/\/tcp$/, "", dest)
            if (dest !~ /^[0-9,:]+$/) { bad=1; next }
            count=split(dest, items, ",")
            for (j=1;j<=count;j++) {
                n=split(items[j], bounds, ":")
                if ((n==1 && bounds[1]==port) || (n==2 && bounds[1]<=port && bounds[2]>=port)) bad=1
            }
        }
        END { exit bad }
    ' <<< "$rules"; then
        warn "UFW: прежние разрешения могут открывать API $NODE_PORT не только панели. Чужие правила не удалены; проверьте ufw show added."
        return 1
    fi
}

# Объединяем настройки sshd, работающие сокеты, socket activation и текущий сеанс.
ssh_ports() {
    local ports p out=""
    ports="$(
        sshd -T 2>/dev/null | awk '/^port /{print $2}' || true
        ss -tlnpH 2>/dev/null | awk '/"sshd"/ {n=split($4,a,":"); print a[n]}' || true
        systemctl show -p Listen --value ssh.socket sshd.socket 2>/dev/null \
            | awk '{for(i=2;i<=NF;i++) if ($i=="(Stream)") {n=split($(i-1),a,":"); print a[n]}}' || true
        printf '%s\n' "${SSH_CONNECTION:-}" | awk 'NF==4 {print $4}'
    )"
    while IFS= read -r p; do
        is_port "$p" || continue
        out="${out}${out:+$'\n'}$p"
    done <<< "$ports"
    [ -n "$out" ] || return 1
    sort -un <<< "$out"
}

network_ports() {
    local p
    # Ведущие нули меняют смысл сравнения номеров портов.
    for p in "$NODE_PORT" "$CONNECT_PORT" "${SELFSTEAL_PORT:-9443}"; do
        if ! [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] || ! is_port "$p"; then die "Некорректный порт: $p"; fi
    done
    [ "$NODE_PORT" != "$CONNECT_PORT" ] || die "API совпадает с портом клиентов."
    check_port_owner "$NODE_PORT" remnanode || die "Конфликт API $NODE_PORT/tcp: порт занят или владелец неизвестен."
    if [ "${PROFILE:-}" != hy2 ]; then
        check_port_owner "$CONNECT_PORT" remnanode || die "Конфликт Xray $CONNECT_PORT/tcp: проверьте владельца."
    fi
    if [ "$HYSTERIA" = yes ]; then
        check_port_owner "$CONNECT_PORT" remnanode udp || die "Конфликт Hysteria2 $CONNECT_PORT/udp: проверьте владельца."
    fi
    if [ "$USE_SELFSTEAL" = yes ]; then
        [ "$NODE_PORT" != 80 ] && [ "$CONNECT_PORT" != 80 ] || die "Для Caddy требуется отдельный 80/tcp."
        check_port_owner 80 selfsteal tcp "$BIND_IP" || die "Конфликт Caddy $BIND_IP:80/tcp."
        if [ "${PROFILE:-}" = hy2 ]; then
            check_port_owner "$CONNECT_PORT" selfsteal tcp "$BIND_IP" || die "Конфликт HTTPS $BIND_IP:$CONNECT_PORT."
        else
            case "$SELFSTEAL_PORT" in
                80|"$CONNECT_PORT"|"$NODE_PORT") die "Порт Caddy $SELFSTEAL_PORT совпадает с другим портом." ;;
            esac
            check_port_owner "$SELFSTEAL_PORT" selfsteal tcp 127.0.0.1 || die "Конфликт Caddy 127.0.0.1:$SELFSTEAL_PORT."
        fi
    fi
}

# Владение требует и локальной записи, и точного комментария UFW.
hy2_ufw_status() {
    local rules
    rules="$(LC_ALL=C ufw show added)" || return 1
    awk -v p="$CONNECT_PORT/udp" -v tag="hysteria2 QUIC $CONNECT_PORT" '
        $1=="ufw" && $2=="allow" && $3==p {
            s=$0; sub(/^ufw allow [0-9]+\/udp comment /, "", s)
            gsub(/^\047|\047$/, "", s)
            if (s==tag) own++; else other++
        }
        END {if (other || own>1) print "other"; else if (own) print "tagged"; else print "absent"}
    ' <<< "$rules"
}

hy2_ufw_enable() {
    local state file="$STATE_DIR/ufw-hy2.port"
    check_port_owner "$CONNECT_PORT" remnanode udp "${1:-0.0.0.0}" || return 1
    state="$(hy2_ufw_status)" || return 1
    if [ -f "$file" ] && ! grep -Fxq "$CONNECT_PORT" "$file"; then
        warn "Сохранено правило другого порта HY2. Сначала проверьте UFW."
        return 1
    fi
    if [ "$state" != absent ]; then
        [ "$state" = tagged ] && [ -f "$file" ] && return 0
        warn "Уже существует правило $CONNECT_PORT/udp. Его владелец неизвестен, оставляю без изменений."
        return 0
    fi
    ufw allow "$CONNECT_PORT/udp" comment "hysteria2 QUIC $CONNECT_PORT" >/dev/null || return 1
    (umask 077; printf '%s\n' "$CONNECT_PORT" > "$file") || return 1
}

hy2_ufw_disable() {
    local state file="$STATE_DIR/ufw-hy2.port"
    state="$(hy2_ufw_status)" || return 1
    if [ "$state" = absent ] && [ ! -f "$file" ]; then return 0; fi
    if [ "$state" != tagged ] || ! grep -Fxq "$CONNECT_PORT" "$file" 2>/dev/null; then
        warn "Не удалось подтвердить владельца правила $CONNECT_PORT/udp. Проверьте UFW вручную."
        return 1
    fi
    ufw --force delete allow "$CONNECT_PORT/udp" comment "hysteria2 QUIC $CONNECT_PORT" >/dev/null || return 1
    [ "$(hy2_ufw_status)" = absent ] || return 1
    rm -f "$file"
}

firewall_preflight() {
    local p
    check_api_firewall || die "Нельзя подтвердить доступ к API только от панели. Проверьте UFW."
    SSH_PORTS="$(ssh_ports)" || die "Не удалось определить SSH-порт(ы), UFW не включён."
    for p in $SSH_PORTS; do
        [ "$p" != "$NODE_PORT" ] || die "Конфликт SSH с API на $p."
        if [ "${PROFILE:-}" != hy2 ] || [ "$USE_SELFSTEAL" = yes ]; then
            [ "$p" != "$CONNECT_PORT" ] || die "Конфликт SSH с портом $p."
        fi
        if [ "$USE_SELFSTEAL" = yes ]; then
            [ "$p" != 80 ] && [ "$p" != "$SELFSTEAL_PORT" ] || die "Конфликт SSH с Caddy на $p."
        fi
    done
    if [ -f "$STATE_DIR/ufw-hy2.port" ]; then
        grep -Fxq "$CONNECT_PORT" "$STATE_DIR/ufw-hy2.port" || die "Перед сменой порта HY2 проверьте прежнее правило UFW."
        [ "$(hy2_ufw_status)" = tagged ] || die "Сохранённое правило HY2 отличается от UFW."
    elif [ "$HYSTERIA" = yes ]; then
        hy2_ufw_status >/dev/null || die "Ошибка чтения UFW."
    fi
}

network_firewall() {
    local p
    network_ports
    if [ "$SKIP_FIREWALL" = true ]; then warn "Пропущено (--skip-firewall)"; return 0; fi
    firewall_preflight
    # На уже защищённом VPS не расширяем действующие разрешения SSH.
    if [ "$UFW_ACTIVE" = no ]; then
        for p in $SSH_PORTS; do
            ufw allow "$p/tcp" comment 'SSH' >/dev/null || die "Ошибка UFW для SSH $p."
        done
    fi
    if [ "$USE_SELFSTEAL" = yes ]; then
        ufw allow 80/tcp comment 'ACME HTTP-01 + redirect' >/dev/null || die "Ошибка UFW для HTTP."
    fi
    if [ "${PROFILE:-}" != hy2 ] || [ "$USE_SELFSTEAL" = yes ]; then
        ufw allow "$CONNECT_PORT/tcp" comment "remnanode inbound $CONNECT_PORT" >/dev/null || die "Ошибка UFW для TCP."
    fi
    if [ "$HYSTERIA" = yes ]; then
        hy2_ufw_enable || die "Не удалось разрешить HY2 в UFW."
    elif [ -f "$STATE_DIR/ufw-hy2.port" ]; then
        hy2_ufw_disable || die "Не удалось удалить прежнее правило HY2 в UFW."
    fi
    ufw allow from "$PANEL_IP" to any port "$NODE_PORT" proto tcp comment "remnanode API $NODE_PORT" >/dev/null \
        || die "Ошибка UFW для API."
    if [ "$UFW_ACTIVE" = no ]; then
        ufw --force enable >/dev/null || die "Не удалось включить UFW."
    fi
    ok "Правила UFW применены"
}

network_helper() {
    cat <<'SCRIPT_EOF'
#!/bin/bash
# Remnawave network helper v2
set -euo pipefail
export LC_ALL=C
umask 077
CONF=/etc/remnawave-setup/net.env
OWNED=/etc/remnawave-setup/net.owned
UNIT=/etc/systemd/system/rw-secondary-ip.service
HELPER=/usr/local/sbin/rw-secondary-ip.sh
fail() { echo "rw-secondary-ip: $*" >&2; exit 1; }
valid_ip() {
    local octet
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && [ "$1" != 0.0.0.0 ] && [ "$1" != 255.255.255.255 ] || return 1
    for octet in ${1//./ }; do [[ "$octet" != 0?* ]] && [ "$octet" -le 255 ] || return 1; done
}
read_net() {
    local key val
    MODE= IP1= IP2= IFACE= GW=
    while IFS='=' read -r key val; do
        case "$key" in
            MODE|IP1|IP2|IFACE|GW) printf -v "$key" '%s' "$val" ;;
            BIND_IP|''|\#*) ;;
            *) fail "неизвестный параметр в $1" ;;
        esac
    done < "$1"
    if [ "$MODE" = single ]; then
        IP1= IP2= IFACE= GW=
    else
        [ "$MODE" = dual ] && valid_ip "$IP1" && valid_ip "$IP2" && valid_ip "$GW" \
            && [ "$IP1" != "$IP2" ] && [[ "$IFACE" =~ ^[[:alnum:]_][[:alnum:]_.-]{0,14}$ ]] || fail "ошибка данных в $1"
    fi
}
write_net() {
    local tmp
    tmp="$(mktemp "$1.XXXXXX")"
    printf 'MODE=%s\nIP1=%s\nIP2=%s\nIFACE=%s\nGW=%s\nBIND_IP=%s\n' \
        "$MODE" "$IP1" "$IP2" "$IFACE" "$GW" "${IP1:-0.0.0.0}" > "$tmp"
    mv -f "$tmp" "$1"
}
unit_file() {
    cat <<'EOF'
[Unit]
Description=Remnawave network scheme (1 or 2 IP)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/rw-secondary-ip.sh

[Install]
WantedBy=multi-user.target
EOF
}
# Проверяем не только priority, но и ссылки других правил на таблицу 100.
inspect_routes() {
    local rules routes nat line
    rules="$(ip -4 -N rule show)" || fail "ip rule show"
    while read -r line; do
        line="$(awk '{$1=$1;print}' <<< "$line")"
        if [[ "$line" == 1000:* || " $line " == *" lookup 100 "* ]]; then
            [ -n "$old_ip" ] && [ "$rule" = no ] \
                && [ "$line" = "1000: from $old_ip lookup 100" ] || fail "занят priority 1000 или table 100: $line"
            rule=yes
        fi
    done <<< "$rules"
    if ! routes="$(ip -4 route show table 100 2>&1)"; then
        [[ "$routes" == *"FIB table does not exist"* ]] || fail "$routes"
        routes=""
    fi
    while read -r line; do
        [ -n "$line" ] || continue
        line="$(awk '{$1=$1;print}' <<< "$line")"
        [ -n "$old_ip" ] && [ "$route" = no ] && [ "$line" = "default via $old_gw dev $old_dev src $old_ip" ] \
            || fail "чужой маршрут в таблице 100: $line"
        route=yes
    done <<< "$routes"
    nat="$(iptables -t nat -S POSTROUTING)" || fail "не удалось прочитать SNAT"
    while read -r line; do
        line="${line//\"/}"
        [[ " $line " == *" --comment rw-secondary-ip "* ]] || continue
        [ -n "$old_ip" ] && [ "$snat" = no ] && [ "$line" = "-A POSTROUTING ${old_nat[*]}" ] \
            || fail "неизвестное правило SNAT с меткой rw-secondary-ip"
        snat=yes
    done <<< "$nat"
    if [ "$MODE" = dual ]; then
        addresses="$(ip -o -4 addr show)" || fail "ip addr show"
        for addr in "$IP1" "$IP2"; do
            dev="$(awk -v a="$addr" 'index($4,a "/")==1 {sub(/@.*/,"",$2);print $2}' <<< "$addresses")"
            [ -z "$dev" ] || [ "$dev" = "$IFACE" ] || fail "$addr уже на $dev"
        done
    fi
}
apply_routes() {
    if [ "$old_ip $old_dev $old_gw" != "$IP2 $IFACE $GW" ]; then
        if [ "$snat" = yes ]; then iptables -t nat -D POSTROUTING "${old_nat[@]}"; fi
        if [ "$rule" = yes ]; then ip -4 rule del priority 1000 from "$old_ip/32" table 100; fi
        if [ "$route" = yes ]; then ip -4 route del default via "$old_gw" dev "$old_dev" src "$old_ip" table 100; fi
        snat=no rule=no route=no
    fi
    if [ "$MODE" = dual ]; then
        for addr in "$IP1" "$IP2"; do
            if ! awk -v a="$addr" 'index($4,a "/")==1 {found=1} END{exit !found}' <<< "$addresses"; then
                ip addr add "$addr/32" dev "$IFACE"
            fi
        done
        [ "$route" = yes ] || ip -4 route add default via "$GW" dev "$IFACE" src "$IP2" table 100
        [ "$rule" = yes ] || ip -4 rule add priority 1000 from "$IP2/32" table 100
        [ "$snat" = yes ] || iptables -t nat -A POSTROUTING -o "$IFACE" -m conntrack --ctstate NEW \
            -m comment --comment rw-secondary-ip -j SNAT --to-source "$IP2"
        write_net "$OWNED"
    elif [ -f "$OWNED" ]; then
        rm -f "$OWNED"
    fi
}

action="${1:---boot}"
case "$action" in
    --check|--apply|--install) candidate="${2:?net.env}" ;;
    --boot) candidate="$CONF" ;;
    *) fail "ожидается --check или --apply и путь к net.env" ;;
esac
legacy=no
if [ -e "$HELPER" ]; then
    digest="$(sha256sum "$HELPER")"
    if [ "${digest%% *}" = c198bc10538cc15eb5f7dee33e045a83f5a4397551d4940144184d87e8fa0f20 ]; then
        legacy=yes
    elif ! grep -Fqx '# Remnawave network helper v2' "$HELPER"; then
        fail "посторонний $HELPER"
    fi
fi
if [ -e "$UNIT" ] && ! unit_file | cmp -s - "$UNIT"; then fail "посторонний $UNIT"; fi
old_ip= old_dev= old_gw=
if [ -f "$OWNED" ]; then
    read_net "$OWNED"
    [ "$MODE" = dual ] || fail "некорректный net.owned"
    old_ip="$IP2" old_dev="$IFACE" old_gw="$GW"
elif [ -f "$CONF" ]; then
    read_net "$CONF"
    if [ "$MODE" = dual ]; then
        [ "$legacy" = yes ] && [ -f "$UNIT" ] || fail "нет подтверждения владельца прежней схемы"
        old_ip="$IP2" old_dev="$IFACE" old_gw="$GW"
    fi
fi
read_net "$candidate"
old_nat=(-o "$old_dev" -m conntrack --ctstate NEW -m comment --comment rw-secondary-ip -j SNAT --to-source "$old_ip")
snat=no rule=no route=no
if [ "$MODE" = dual ] || [ -n "$old_ip" ]; then
    inspect_routes
    if [ "$legacy" = yes ] && [ -n "$old_ip" ] && [ "$snat" = no ] && { [ "$route" = yes ] || [ "$rule" = yes ]; }; then
        fail "нет помеченного SNAT версии 1.3.5, проверьте владельца таблицы 100"
    fi
fi
[ "$action" != --check ] || exit 0
apply_routes
[ "$action" != --boot ] || exit 0
if [ "$action" = --install ]; then
    install -m 0755 "$0" "$HELPER"
fi
write_net "$CONF"
if [ "$MODE" = dual ]; then
    if [ ! -f "$UNIT" ]; then
        unit_file > "$UNIT"
        chmod 644 "$UNIT"
        systemctl daemon-reload
    fi
    systemctl enable --now rw-secondary-ip.service
elif [ -f "$UNIT" ]; then
    systemctl disable --now rw-secondary-ip.service
    rm -f "$UNIT"
    systemctl daemon-reload
fi
SCRIPT_EOF
}

network_candidate() {
    if [ "$DUAL_IP" = yes ]; then
        printf 'MODE=dual\nIP1=%s\nIP2=%s\nIFACE=%s\nGW=%s\n' "$IP1" "$IP2" "$IFACE" "$GW"
    else
        printf 'MODE=single\n'
    fi
}

network_preflight() {
    local stage="${1:-preview}" route
    is_host_ipv4 "${PANEL_IP%/32}" || die "Для API необходим один IPv4 панели без подсети."
    BIND_IP=0.0.0.0
    if [ "$DUAL_IP" = yes ]; then BIND_IP="$IP1"; fi
    if command -v ss >/dev/null; then
        network_ports
    elif [ "$stage" = preview ]; then
        warn "Проверка портов отложена до установки iproute2."
    else
        die "Для проверки портов нужен ss (iproute2)."
    fi
    if [ "$SKIP_FIREWALL" != true ]; then
        if command -v ufw >/dev/null && command -v ss >/dev/null; then
            firewall_preflight
        elif [ "$stage" = preview ]; then
            warn "Проверка UFW и SSH отложена до установки пакетов."
        else
            die "Для настройки firewall нужны UFW и ss."
        fi
    fi
    if [ "$DUAL_IP" = yes ] || [ -f "$STATE_DIR/net.owned" ] || grep -qx MODE=dual "$STATE_DIR/net.env" 2>/dev/null; then
        if ! command -v ip >/dev/null || ! command -v iptables >/dev/null; then
            [ "$stage" = preview ] || die "Нужны iproute2 и iptables."
            warn "Проверка маршрутов отложена до установки пакетов."
            return 0
        fi
    fi
    if [ "$DUAL_IP" = yes ]; then
        route="$(ip -o -4 route show default)" || die "Ошибка чтения маршрута по умолчанию."
        IFACE="$(awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' <<< "$route")"
        GW="$(awk 'NR==1 {for(i=1;i<NF;i++) if($i=="via") print $(i+1)}' <<< "$route")"
        note "Два IP: настройка SNAT для новых исходящих соединений через $IFACE на всём сервере."
    fi
    network_helper | bash -s -- --check <(network_candidate) || die "Конфликт сетевой схемы."
}

# Сохраняем только булев DNS-флаг после успешной транзакции.
set_answer() {
    [ "$1" = USE_DNS ] || return 1
    sed -i '/^USE_DNS=/d' "$ANSWERS_FILE" || return 1
    printf "USE_DNS='%s'\n" "$2" >> "$ANSWERS_FILE"
}

# BEGIN DNS_TRANSACTION — общий формат снимка для установщика и nodego.
dns_path() {
    case "$1" in
        resolved.conf) printf '%s\n' /etc/systemd/resolved.conf ;;
        resolv.conf) printf '%s\n' /etc/resolv.conf ;;
        cloud.conf) printf '%s\n' /etc/cloud/cloud.cfg.d/99-remnawave-resolv.cfg ;;
        adguard.conf) printf '%s\n' /etc/systemd/resolved.conf.d/99-adguard-dot.conf ;;
        *) return 1 ;;
    esac
}

dns_snapshot() {
    local dest="$1" key path enabled active
    enabled="$(systemctl is-enabled systemd-resolved 2>/dev/null)" || true
    active="$(systemctl is-active systemd-resolved 2>/dev/null)" || true
    case "$enabled" in enabled|enabled-runtime|disabled|static|indirect) ;; *) err "неподдерживаемое состояние systemd-resolved: $enabled"; return 1 ;; esac
    case "$active" in active|inactive) ;; *) err "нестабильное состояние systemd-resolved: $active"; return 1 ;; esac
    mkdir -m 700 "$dest" || return 1
    for key in resolved.conf resolv.conf cloud.conf adguard.conf; do
        path="$(dns_path "$key")" || return 1
        if [ -e "$path" ] || [ -L "$path" ]; then
            [ ! -d "$path" ] || return 1
            cp -a -- "$path" "$dest/$key" || return 1
        else
            : > "$dest/$key.absent" || return 1
        fi
    done
    printf '%s\n' "$enabled" > "$dest/enabled" || return 1
    printf '%s\n' "$active" > "$dest/active" || return 1
    : > "$dest/complete"
}

dns_restore() {
    local src="$1" key path enabled active
    [ -f "$src/complete" ] || return 1
    read -r enabled < "$src/enabled" || return 1
    read -r active < "$src/active" || return 1
    # Проверяем весь снимок до первого изменения.
    case "$enabled" in enabled|enabled-runtime|disabled|static|indirect) ;; *) return 1 ;; esac
    case "$active" in active|inactive) ;; *) return 1 ;; esac
    for key in resolved.conf resolv.conf cloud.conf adguard.conf; do
        [ -e "$src/$key" ] || [ -L "$src/$key" ] || [ -f "$src/$key.absent" ] || return 1
    done
    for key in resolved.conf resolv.conf cloud.conf adguard.conf; do
        path="$(dns_path "$key")" || return 1
        rm -f -- "$path" || return 1
        if [ ! -f "$src/$key.absent" ]; then
            cp -a -- "$src/$key" "$path" || return 1
        fi
    done
    case "$enabled" in
        enabled) systemctl enable systemd-resolved >/dev/null 2>&1 || return 1 ;;
        enabled-runtime) systemctl disable systemd-resolved >/dev/null 2>&1 && systemctl enable --runtime systemd-resolved >/dev/null 2>&1 || return 1 ;;
        *) systemctl disable systemd-resolved >/dev/null 2>&1 || return 1 ;;
    esac
    if [ "$active" = active ]; then
        systemctl restart systemd-resolved >/dev/null 2>&1
    else
        systemctl stop systemd-resolved >/dev/null 2>&1
    fi
}

# Совпадает ли текущее состояние с полным снимком. Нужно, чтобы отличить
# «прошлый сбой: trap уже вернул исходные файлы, снимок можно переиспользовать»
# от «файлы после сбоя меняли руками, перезаписывать их нельзя».
dns_snapshot_matches() {
    local snap="$1" key path
    [ -f "$snap/complete" ] || return 1
    for key in resolved.conf resolv.conf cloud.conf adguard.conf; do
        path="$(dns_path "$key")" || return 1
        if [ -f "$snap/$key.absent" ]; then
            # В снимке файла не было — сейчас его тоже быть не должно.
            if [ -e "$path" ] || [ -L "$path" ]; then return 1; fi
        elif [ -L "$snap/$key" ]; then
            # В снимке был симлинк — сверяем и тип, и цель.
            if [ ! -L "$path" ]; then return 1; fi
            if [ "$(readlink -- "$snap/$key")" != "$(readlink -- "$path")" ]; then return 1; fi
        else
            if [ ! -f "$path" ] || [ -L "$path" ]; then return 1; fi
            cmp -s -- "$snap/$key" "$path" || return 1
        fi
    done
    return 0
}

dns_probe() {
    # Проверяем реальное разрешение имён, а не только статус службы.
    timeout 20 getent ahostsv4 example.com >/dev/null 2>&1
}

dns_change() (
    local mode="$1" backup="$STATE_DIR/dns-backup" lock="$STATE_DIR/dns-lock"
    local work="" rollback="" committed=false conf rc=0
    umask 077
    mkdir -p "$STATE_DIR" || return 1
    mkdir -m 700 "$lock" 2>/dev/null || { err "DNS уже изменяется; проверьте $lock"; return 1; }
    # Ловушки действуют только в этой подоболочке; при сбое снимок сохраняется.
    trap 'rc=$?; if [ "$committed" = false ]; then err "изменение DNS не завершено"; if [ -n "$rollback" ]; then dns_restore "$rollback" || err "откат DNS не завершён; снимок: $rollback"; warn "снимок сохранён для восстановления: $rollback"; fi; fi; rmdir "$lock"; exit "$rc"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    conf="$(dns_path adguard.conf)" || return 1
    if [ "$mode" = on ]; then
        if [ -e "$conf" ] || [ -L "$conf" ]; then
            err "DNS уже настроен или остался снимок $backup; сначала восстановите исходное состояние"
            return 1
        fi
        if [ -e "$backup" ] || [ -L "$backup" ]; then
            # Прошлое включение не удалось: снимок полный, trap уже вернул файлы,
            # но каталог остался и раньше блокировал повтор навсегда. Повторяем
            # с этим же снимком (не удаляя его), но только если текущее состояние
            # ему соответствует — иначе не перезаписываем чужие правки.
            if dns_snapshot_matches "$backup"; then
                note "снимок прошлого запуска подходит — повторяю с ним"
                rollback="$backup"
            else
                err "DNS уже настроен или остался снимок $backup; сначала восстановите исходное состояние"
                return 1
            fi
        else
            dns_snapshot "$backup" || { err "снимок DNS не создан полностью; проверьте $backup перед повтором"; return 1; }
            rollback="$backup"
        fi
        mkdir -p "$(dirname "$conf")" || return 1
        # Списки сбрасываем в drop-in, основной resolved.conf не редактируем.
        cat > "$conf" <<'EOF' || return 1
[Resolve]
DNS=
DNS=94.140.14.14#dns.adguard-dns.com 94.140.15.15#dns.adguard-dns.com
FallbackDNS=
FallbackDNS=1.1.1.1#cloudflare-dns.com 8.8.8.8#dns.google
Domains=~.
DNSOverTLS=yes
DNSSEC=allow-downgrade
Cache=yes
EOF
        local cloud
        cloud="$(dns_path cloud.conf)" || return 1
        if [ -d "$(dirname "$cloud")" ]; then
            # Не пишем через возможную ссылку на чужой конфиг.
            rm -f -- "$cloud" || return 1
            printf '%s\n' '# Remnawave: resolv.conf управляется systemd-resolved' 'manage_resolv_conf: false' > "$cloud" || return 1
        fi
        systemctl enable systemd-resolved >/dev/null 2>&1 || return 1
        systemctl restart systemd-resolved >/dev/null 2>&1 || return 1
        systemctl is-active --quiet systemd-resolved || return 1
        ln -sfn /run/systemd/resolve/stub-resolv.conf "$(dns_path resolv.conf)" || return 1
        resolvectl flush-caches >/dev/null 2>&1 || return 1
        timeout 20 resolvectl query example.com >/dev/null 2>&1 || return 1
        dns_probe || { err "DNS не отвечает; восстанавливаю исходные настройки"; return 1; }
        set_answer USE_DNS yes || return 1
        committed=true
        ok "AdGuard включён, исходный DNS сохранён в $backup"
    elif [ "$mode" = off ]; then
        if [ ! -f "$backup/complete" ]; then
            err "нет исходного снимка DNS (старая установка): автоматический откат небезопасен"
            warn "восстановите исходные resolved.conf и resolv.conf из своего бэкапа; текущие файлы не изменены"
            return 1
        fi
        work="$(mktemp -d "$STATE_DIR/dns-current.XXXXXXXXXX")" || return 1
        dns_snapshot "$work/snapshot" || return 1
        rollback="$work/snapshot"
        dns_restore "$backup" || return 1
        dns_probe || { err "исходный DNS не отвечает; возвращаю AdGuard"; return 1; }
        set_answer USE_DNS no || return 1
        committed=true
        rm -rf -- "$backup" "$work" || return 1
        ok "AdGuard выключен, исходные файлы и состояние службы восстановлены"
    else
        return 1
    fi
)
# END DNS_TRANSACTION

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "")"

# ============================================================================
#  Проверка сети и DNS (до установки)
# ============================================================================
net_check() {
    local pub_ip="" le_code="" zs_code="" gh_code="" dh_code="" a_ip="" warned=0 local_ips="" expect_ips=""

    hdr "Проверка сети и DNS"

    pub_ip="$(curl -4 -fsS --max-time 8 https://ifconfig.io 2>/dev/null || true)"
    if [ -n "$pub_ip" ]; then
        ok "внешний IP (выход): $pub_ip"
    else
        warn "не удалось определить внешний IP — проверьте выход в интернет"
        warned=$((warned + 1))
    fi

    # A-запись домена должна указывать на тот адрес, на который подключаются
    # клиенты: в схеме с двумя IP это IP входа (--ip1), а не адрес выхода.
    if [ "$DUAL_IP" = "yes" ] && [ -n "${IP1:-}" ] && [ "$IP1" != "$pub_ip" ]; then
        note "IP входа: $IP1 (выход — $pub_ip)"
    fi

    # Адреса, реально назначенные на этом сервере (NAT/докупленные IP,
    # когда автоопределение показывает не то)
    local_ips="$(ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -v '^127\.' || true)"

    # A-запись сверяем со всеми «своими» адресами (интерфейсы + IP входа +
    # внешний), а не с одним автоопределённым: при NAT и дополнительных
    # адресах ifconfig.io показывает адрес выхода и даёт ложную тревогу
    # на полностью рабочем домене.
    expect_ips="$local_ips"
    if [ -n "${IP1:-}" ] && ! printf '%s\n' "$expect_ips" | grep -qx "$IP1"; then
        expect_ips="$expect_ips"$'\n'"$IP1"
    fi
    if [ -n "$pub_ip" ] && ! printf '%s\n' "$expect_ips" | grep -qx "$pub_ip"; then
        expect_ips="$expect_ips"$'\n'"$pub_ip"
    fi

    if [ "$USE_SELFSTEAL" = "yes" ] && [ -n "${DOMAIN:-}" ]; then
        a_ip="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk 'NR==1{print $1}')"
        if [ -z "$a_ip" ]; then
            warn "домен $DOMAIN не резолвится — сертификат не выпустится"
            warned=$((warned + 1))
        elif printf '%s\n' "$expect_ips" | grep -qx "$a_ip"; then
            ok "DNS: $DOMAIN → $a_ip"
        else
            note "A-запись $DOMAIN → $a_ip; адреса этого сервера: $(printf '%s' "$local_ips" | tr '\n' ' ')"
            note "если DNS меняли только что — подождите TTL (5–10 мин); HTTP-01 сверяет A-запись в момент выпуска"
        fi
    fi

    le_code="$(curl -4 -s -o /dev/null -w '%{http_code}' --max-time 8 \
        https://acme-v02.api.letsencrypt.org/directory 2>/dev/null || true)"
    if [ "$le_code" = "200" ]; then
        ok "ACME: Let's Encrypt доступен"
    else
        zs_code="$(curl -4 -s -o /dev/null -w '%{http_code}' --max-time 8 \
            https://acme.zerossl.com/v2/DV90 2>/dev/null || true)"
        warned=$((warned + 1))
        if [ "$zs_code" = "200" ]; then
            warn "Let's Encrypt недоступен (${le_code:-нет ответа}) — похоже, блокировка у хостера"
            note "ZeroSSL доступен: сертификат можно выпустить через DNS-01 (acme.sh)"
        else
            warn "ACME-API недоступны: LE=${le_code:-?}, ZeroSSL=${zs_code:-?}"
            note "автоматический сертификат не выпустится — нужен ручной или DNS-01"
        fi
    fi

    gh_code="$(curl -4 -s -o /dev/null -w '%{http_code}' --max-time 10 \
        "https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}/templates/manifest.tsv" \
        2>/dev/null || true)"
    if [ "$gh_code" = "200" ]; then
        ok "GitHub raw доступен"
    else
        warn "GitHub raw недоступен (${gh_code:-timeout}) — шаблоны и nodego не скачаются"
        warned=$((warned + 1))
    fi

    dh_code="$(curl -4 -s -o /dev/null -w '%{http_code}' --max-time 10 \
        https://registry-1.docker.io/v2/ 2>/dev/null || true)"
    case "$dh_code" in
        200|401|403) ok "Docker Hub доступен" ;;
        *)
            warn "Docker Hub недоступен (${dh_code:-timeout}) — образы не скачаются"
            warned=$((warned + 1))
            ;;
    esac

    # Порт панели не нужен для работы ноды: соединение всегда панель → нода
    # (NODE_PORT). Проверка только по явному --panel-port, иначе молчим.
    if [ -n "${PANEL_PORT:-}" ]; then
        if timeout 4 bash -c "echo > /dev/tcp/${PANEL_IP}/${PANEL_PORT}" 2>/dev/null; then
            ok "панель ${PANEL_IP}:${PANEL_PORT} отвечает (информационно, для ноды не нужно)"
        else
            note "панель ${PANEL_IP}:${PANEL_PORT} не отвечает — не критично, нода подключается не сама"
        fi
    fi

    if [ "$warned" -gt 0 ]; then
        say ""
        warn "предупреждений: $warned — установка продолжится, но проверьте их"
    fi
    say ""
}

# ============================================================================
# BEGIN TUNING
tune_add() {
    local key=$1 requested=$2 current
    current="$(sysctl -n "$key" 2>/dev/null)" || { warn "Недоступен $key, оставляю без изменений"; return 0; }
    if [[ "$current" =~ ^[0-9]+$ && "$requested" =~ ^[0-9]+$ ]] && [ "$current" -ge "$requested" ]; then return 0; fi
    if [ "$current" != "$requested" ]; then
        TUNE_CHANGES+=("$key=$requested")
        TUNE_BEFORE+=("$key=$current")
        note "$key   $current → $requested"
    fi
}
plan_tuning() {
    local groups group cur limit mem bbr current dev
    TUNE_CHANGES=()
    TUNE_BEFORE=()
    case "$TUNING" in
        system) note "Сохраняются параметры ядра, сетевые очереди и системный журнал."; return 0 ;;
        auto) groups=buffers,bbr,mtu,conntrack ;;
        manual:*) groups="${TUNING#manual:}" ;;
        *) die "Режим --tuning system или auto. Для ручного выбора используйте --tune." ;;
    esac
    [[ "$groups" =~ ^[a-z]+(,[a-z]+)*$ ]] || die "Некорректный список групп тюнинга"
    IFS=, read -ra items <<< "$groups"
    for group in "${items[@]}"; do
        case "$group" in
            buffers)
                tune_add net.core.rmem_max 16777216
                tune_add net.core.wmem_max 16777216
                ;;
            bbr)
                bbr="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
                if [[ " $bbr " = *" bbr "* ]]; then tune_add net.ipv4.tcp_congestion_control bbr
                else note "BBR не загружен. Сохраняю текущий алгоритм TCP."; fi
                ;;
            fq)
                dev="$(ip route show default 2>/dev/null | awk 'NR==1 {print $5}' || true)"
                current="$(tc qdisc show dev "$dev" 2>/dev/null || true)"
                note "Очередь ${dev:-интерфейса}   ${current:-не определена}. Меняется только значение для новых интерфейсов."
                if [ -e /sys/module/sch_fq ]; then tune_add net.core.default_qdisc fq
                else note "Модуль sch_fq не обнаружен, текущая очередь сохранена."; fi
                ;;
            mtu) tune_add net.ipv4.tcp_mtu_probing 1 ;;
            conntrack)
                cur="$(sysctl -n net.netfilter.nf_conntrack_count 2>/dev/null || echo 0)"
                limit="$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo 0)"
                mem="$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
                if [ "$limit" -gt 0 ] && [ "${mem:-0}" -ge 1048576 ] && { [ "$TUNING" != auto ] || ((cur * 100 >= limit * 70)); }; then
                    tune_add net.netfilter.nf_conntrack_max 262144
                else note "Conntrack $cur/$limit. Сохраняю текущий лимит."; fi
                ;;
            *) die "Неизвестная группа тюнинга $group" ;;
        esac
    done
}
apply_tuning() {
    local entry file=/etc/sysctl.d/99-remnanode-managed.conf
    [ "${#TUNE_CHANGES[@]}" -ne 0 ] || return 0
    if [ -e "$file" ]; then
        cmp -s "$file" "$STATE_DIR/tuning.conf" || die "Файл $file изменён вручную. Сравните с сохранённой копией."
        cp -a "$file" "$OPS_DIR/previous.conf"
    fi
    printf '%s\n' "${TUNE_BEFORE[@]}" > "$OPS_DIR/sysctl.before"
    { if [ -s "$file" ]; then cat "$file"; fi
      printf '%s\n' "${TUNE_CHANGES[@]}"
    } | awk -F= '{values[$1]=$0} END {for(k in values) print values[k]}' | sort > "$OPS_DIR/sysctl.next"
    for entry in "${TUNE_CHANGES[@]}"; do
        sysctl -q -w "$entry"
        [ "$(sysctl -n "${entry%%=*}")" = "${entry#*=}" ] || die "Не удалось проверить ${entry%%=*}"
    done
    install -m 0644 "$OPS_DIR/sysctl.next" "$file"
    cp "$OPS_DIR/sysctl.next" "$STATE_DIR/tuning.conf"
    ok "Изменения ядра проверены. Прежние значения сохранены в $OPS_DIR/sysctl.before"
}
# END TUNING

# BEGIN INSTALL_STATE
verify_saved_node_env() {
    # Compare data as text. Never source Docker's env file or print its values.
    local row name raw key_seen=false port_seen=false
    while IFS= read -r row || [ -n "$row" ]; do
        row="${row%$'\r'}"
        case "$row" in
            ''|\#*) continue ;;
            NODE_PORT=*) [ "$port_seen" = false ] || return 1; port_seen=true ;;
            SECRET_KEY=*) [ "$key_seen" = false ] || return 1; key_seen=true ;;
            *) return 1 ;;
        esac
        name="${row%%=*}"
        raw="${row#*=}"
        case "$raw" in \'*\'|\"*\") raw="${raw:1:-1}" ;; esac
        [ -n "$raw" ] && [ "$raw" = "${OLD[$name]:-}" ] || return 1
    done < "$NODE_DIR/.env"
    [ "$key_seen" = true ] && [ "$port_seen" = true ]
}

install_receipt() {
    sha256sum < "${BASH_SOURCE[0]}" || return 1
    sha256sum "$ANSWERS_FILE" "$NODE_DIR/.env" "$NODE_DIR/docker-compose.yml" \
        "$STATE_DIR/configs/.active" /usr/local/bin/nodego /usr/local/sbin/rw-{configs,backup,node-update,healthcheck}.sh
}

installation_unchanged() {
    local key actual
    [ "$SCHEMA" = 2 ] && [ "$REPAIR" = false ] && [ "$RECONFIGURE" = false ] &&
        [ "$UPGRADE_SYSTEM" = false ] && [ "$SWAP_EXPLICIT" = false ] &&
        [ "$TUNING" = system ] && [ -z "$PROFILE_FROM" ] || return 1
    [ -s "$STATE_DIR/last-apply.sha256" ] && [ -s "$STATE_DIR/managed.sha256" ] &&
        [ -f "${BASH_SOURCE[0]}" ] && [ ! -e "$STATE_DIR/first-run.incomplete" ] || return 1
    for key in PROFILE PANEL_IP PANEL_PORT NODE_PORT SECRET_KEY CONNECT_PORT HYSTERIA USE_SELFSTEAL \
            DOMAIN SELFSTEAL_PORT TEMPLATE DUAL_IP IP1 IP2 USE_DNS AUTO_UPDATE ALERTS TG_TOKEN TG_CHAT \
            CERT_DIR CERT_SOURCE USE_UFW; do
        [[ -v "OLD[$key]" && "${OLD[$key]}" = "${!key}" ]] || return 1
    done
    actual="$(install_receipt 2>/dev/null)" || return 1
    [ "$actual" = "$(cat "$STATE_DIR/last-apply.sha256")" ]
}

archive_old_cron() {
    local cron=/etc/cron.d/remnawave-maintenance
    local original=0f9398493846a5e23f4c30a9d111101fdf7631201a91a296ac8ea557d84b6b5e
    [ -e "$cron" ] || return 0
    if [ -f "$cron" ] && [ ! -L "$cron" ] && printf '%s  %s\n' "$original" "$cron" | sha256sum --status -c -; then
        mv -T -- "$cron" "$OPS_DIR/old/remnawave-maintenance" || warn "Проверьте старую очистку журналов в $cron."
    else
        warn "Нестандартное задание $cron сохранено. Проверьте его вручную."
    fi
}

begin_snapshot() {
    local item
    umask 077
    OPS_DIR="$(mktemp -d /etc/.remnanode-txn.XXXXXXXX)"
    mkdir -p "$NODE_DIR" "$OPS_DIR/old"
    for item in answers.env alerts.env net.env net.owned configs tuning.conf managed.sha256 last-apply.sha256; do
        if [ -e "$STATE_DIR/$item" ]; then cp -a "$STATE_DIR/$item" "$OPS_DIR/old/"; fi
    done
    snapshot_node || die "Не удалось создать снимок ноды."
    printf '%s\n' "$NODE_SNAPSHOT" > "$OPS_DIR/node.path"
    : > "$OPS_DIR/incomplete"
    INSTALL_OK=false
    NODE_CHANGED=false
    trap 'end_operation "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    umask 022
}
end_operation() {
    local rc=$1 f file=/etc/sysctl.d/99-remnanode-managed.conf
    trap - EXIT INT TERM HUP
    set +e
    if [ -d "$ASSET_DIR" ]; then rm -rf -- "$ASSET_DIR"; fi
    if [ "$INSTALL_OK" = true ] && [ "$rc" -eq 0 ]; then
        rm -f "$OPS_DIR/incomplete"
        mv "$OPS_DIR" "/etc/.remnanode-last-${OPS_DIR##*.}" || warn "Снимок остался в $OPS_DIR"
        exit 0
    fi
    warn "Сбой. Снимок для проверки сохранён в $OPS_DIR"
    if [ -s "$OPS_DIR/sysctl.before" ]; then
        sysctl -p "$OPS_DIR/sysctl.before" >/dev/null || warn "Не все параметры ядра восстановлены"
        if [ -f "$OPS_DIR/previous.conf" ]; then
            cp -a "$OPS_DIR/previous.conf" "$file"
        elif cmp -s "$file" "$OPS_DIR/sysctl.next"; then rm -f "$file"; fi
    fi
    if [ -s "$OPS_DIR/old/answers.env" ]; then
        for f in answers.env alerts.env tuning.conf managed.sha256 last-apply.sha256; do
            if [ -f "$OPS_DIR/old/$f" ]; then cp -a "$OPS_DIR/old/$f" "$STATE_DIR/"
            elif [ -f "$STATE_DIR/$f" ]; then mv "$STATE_DIR/$f" "$OPS_DIR/failed-$f"; fi
        done
        if [ -d "$OPS_DIR/old/configs" ]; then
            if [ -d "$STATE_DIR/configs" ]; then mv "$STATE_DIR/configs" "$OPS_DIR/failed-configs"; fi
            cp -a "$OPS_DIR/old/configs" "$STATE_DIR/"
        fi
    fi
    if [ "$NODE_CHANGED" = true ] && [ -f "$NODE_SNAPSHOT/docker-compose.yml" ]; then
        rollback_node || warn "Возврат прежней ноды не подтверждён. Снимок $NODE_SNAPSHOT"
    fi
    warn "Проверьте состояние сети, DNS и служб. Установленные пакеты автоматически не удаляются."
    exit "$rc"
}
# END INSTALL_STATE

emit_node_update() {
    cat <<'EOS'
#!/bin/bash
# Для CLI и таймера используется один механизм проверки и отката.
set -uo pipefail
umask 077
DIR=/opt/remnanode
LOG=/var/log/remnawave-update.log
say() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; }

cd "$DIR" || exit 1
# Не допускаем одновременно ручное и плановое обновление.
if [ "${RW_LOCK_HELD:-0}" != 1 ]; then exec 9>/run/lock/remnanode-ops.lock || exit 1; fi
flock -n 9 || { say "обновление уже выполняется"; exit 1; }
OLD_ID="$(docker inspect --format '{{.Image}}' remnanode 2>/dev/null || true)"
OLD_REF="$(docker inspect --format '{{.Config.Image}}' remnanode 2>/dev/null || true)"
NODE_PORT="$(sed -n 's/^NODE_PORT=//p' .env | tr -d '\"\047\r' | head -n1)"
[[ "$NODE_PORT" =~ ^[0-9]+$ ]] || { say "неизвестен NODE_PORT"; exit 1; }
[ -n "$OLD_ID" ] && [ -n "$OLD_REF" ] || { say "нет образа для отката"; exit 1; }
case "${1:-update}" in
    update) ;;
    rollback)
        TARGET="$(docker image inspect -f '{{.Id}}' remnawave/node:rollback 2>/dev/null)" || exit 1
        [[ "$TARGET" =~ ^sha256:[0-9a-f]{64}$ ]] || { say "нет образа для возврата"; exit 1; }
        ;;
    *) say "nodego update [rollback]"; exit 2 ;;
esac

check_port_owner() { # порт, контейнер
    local port="$1" container="$2" listeners pids pid owners listener
    listeners="$(ss -tlnpH "sport = :$port" 2>/dev/null)" || return 1
    [ -n "$listeners" ] || return 0
    owners="$(docker top "$container" -eo pid 2>/dev/null | awk 'NR>1 {print $1}')" || return 1
    while IFS= read -r listener; do
        pids="$(printf '%s\n' "$listener" | grep -oE 'pid=[0-9]+' | cut -d= -f2)" || return 1
        [ -n "$pids" ] || return 1
        for pid in $pids; do
            printf '%s\n' "$owners" | grep -qx "$pid" || return 1
        done
    done <<< "$listeners"
}

node_ready() {
    local n=0 good=0
    while [ "$n" -lt 30 ]; do
        if [ "$(docker inspect -f '{{.State.Running}}' remnanode 2>/dev/null)" = true ] \
            && ss -tlnH "sport = :$NODE_PORT" 2>/dev/null | grep -q . \
            && check_port_owner "$NODE_PORT" remnanode; then
            good=$((good + 1))
            [ "$good" -ge 3 ] && return 0
        else
            good=0
        fi
        n=$((n + 1)); sleep 2
    done
    return 1
}

start_image() (
    local override
    override="$(mktemp "$DIR/.rollback.XXXXXX.yml")" || exit 1
    trap 'rm -f -- "$override"' EXIT
    printf 'services:\n  remnanode:\n    image: %s\n' "$1" > "$override" || exit 1
    docker compose -f docker-compose.yml -f "$override" up -d --pull never remnanode >>"$LOG" 2>&1 &&
        node_ready && [ "$(docker inspect --format '{{.Image}}' remnanode)" = "$1" ]
)

managed=false
if grep -qE '^    image: remnawave/node@sha256:[0-9a-f]{64} # managed-node-image$' docker-compose.yml 2>/dev/null; then managed=true; fi
pin_current() {
    local ref="$1" digest tmp
    [ "$managed" = true ] || return 0
    digest="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" |
        grep -E '^remnawave/node@sha256:[a-f0-9]{64}$' | sed -n '1p')" || return 1
    [ -n "$digest" ] || return 1
    tmp="$(mktemp "$DIR/.pin.XXXXXXXX")" || return 1
    sed -E "s|^    image: remnawave/node@sha256:[0-9a-f]{64} # managed-node-image$|    image: $digest # managed-node-image|" \
        docker-compose.yml > "$tmp" && docker compose -f "$tmp" config -q && mv -fT "$tmp" docker-compose.yml
}
if [ "${1:-}" = rollback ]; then
    say "Возвращаю предыдущий образ"
    if start_image "$TARGET" && pin_current "$TARGET"; then
        say "Предыдущий образ запущен. Перед обновлением проверьте тег в Compose и расписание."
        exit 0
    fi
else
    say "== pull =="
    if [ "$managed" = true ]; then
        docker pull remnawave/node:latest >>"$LOG" 2>&1 || { say "Ошибка загрузки, нода оставлена как есть"; exit 1; }
        NEW_REF=remnawave/node:latest
    else
        docker compose pull -q remnanode >>"$LOG" 2>&1 || { say "pull не удался — обновление пропущено"; exit 1; }
        NEW_REF="$(docker compose config --images remnanode 2>/dev/null || true)"
    fi
    if [ -n "$NEW_REF" ] && [ "$(docker image inspect -f '{{.Id}}' "$NEW_REF" 2>/dev/null)" = "$OLD_ID" ]; then
        say "Образ не изменился. Предыдущий образ сохранён."
        exit 0
    fi
    # Отдельный тег удерживает старый образ до проверки результата.
    docker tag "$OLD_ID" remnawave/node:rollback >>"$LOG" 2>&1 || exit 1
    if [ "$managed" = true ]; then
        image_id="$(docker image inspect -f '{{.Id}}' "$NEW_REF")" || exit 1
        if start_image "$image_id" && pin_current "$image_id"; then
            say "Обновление проверено. В Compose закреплён новый образ."
            exit 0
        fi
    elif docker compose up -d --pull never remnanode >>"$LOG" 2>&1 && node_ready; then
        say "== ok (контейнер и API) =="
        exit 0
    fi
fi
say "Запуск или проверка API не удались. Возвращаю исходный образ."
if start_image "$OLD_ID"; then
    say "Старый образ восстановлен"
    case "$OLD_REF" in *@*|sha256:*) : ;; *) docker tag "$OLD_ID" "$OLD_REF" >>"$LOG" 2>&1 || say "Проверьте тег Compose" ;; esac
else
    say "ОШИБКА: откат не восстановил API. Требуется ручная проверка."
fi
exit 1
EOS
}

emit_backup() {
    cat <<'BACKUP_EOF'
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
BACKUP_EOF
}

emit_healthcheck() {
    cat <<'HEALTH_EOF'
#!/bin/bash
# Проверка состояния ноды.
#   без аргументов — режим таймера: сравнивает с прошлым состоянием и
#                    отправляет алерт в Telegram только при изменениях
#   --report       — подробный отчёт без алертов (nodego doctor)
set -uo pipefail

CONF=/etc/remnawave-setup/alerts.env
ANSWERS=/etc/remnawave-setup/answers.env
NET=/etc/remnawave-setup/net.env
NODE_ENV=/opt/remnanode/.env
STATE_DIR=/var/lib/rw-healthcheck
STATE="$STATE_DIR/state"

REPORT=false; STRICT=false; JSON=false; FULL=false
for opt in "$@"; do
    REPORT=true
    case "$opt" in
        --report) ;;
        --strict) STRICT=true ;;
        --json) JSON=true ;;
        --full) FULL=true ;;
        *) echo "nodego doctor [--strict] [--json] [--full]" >&2; exit 2 ;;
    esac
done
umask 077
HYSTERIA=no; PROFILE=""; CONNECT_PORT=443; USE_SELFSTEAL=no; PANEL_IP=""
warn() { :; }
if [ -r /usr/local/sbin/rw-ufw.sh ]; then
    # shellcheck disable=SC1091
    . /usr/local/sbin/rw-ufw.sh
fi

ALERTS=no; TG_TOKEN=""; TG_CHAT=""
MODE=single; IP1=""; IP2=""; DOMAIN=""; SELFSTEAL_PORT="9443"
# Порядок важен: alerts.env читается ПОСЛЕДНИМ. В answers.env лежат ALERTS/TG_*
# на момент установки, и если прочитать их после alerts.env, настройки алертов,
# изменённые через nodego, молча теряются.
# shellcheck disable=SC1090
[ -f "$ANSWERS" ] && . "$ANSWERS"
# shellcheck disable=SC1090
[ -f "$NET" ]     && . "$NET"
# shellcheck disable=SC1090
[ -f "$CONF" ]    && . "$CONF"

NODE_PORT="${NODE_PORT:-2222}"
if [ -f "$NODE_ENV" ]; then
    _p="$(grep -E '^NODE_PORT=' "$NODE_ENV" 2>/dev/null | head -1 | cut -d= -f2 | tr -d '"')"
    [ -n "${_p:-}" ] && NODE_PORT="$_p"
fi

RESULTS=()
problems=()

run_check() { # run_check <key> <человеческое описание> <команда...>
    local key="$1" label="$2"; shift 2
    if "$@" >/dev/null 2>&1; then
        RESULTS+=("$key|ok|$label")
    else
        RESULTS+=("$key|fail|$label")
        problems+=("$label")
    fi
}

c_container() {
    local st
    st="$(docker inspect -f '{{.State.Running}}' remnanode 2>/dev/null || echo missing)"
    [ "$st" = "true" ]
}

c_port() {
    local port="$1" proto="$2"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    ss "-${proto:0:1}lnH" "sport = :$port" | grep -q . && check_port_owner "$port" remnanode "$proto"
}

c_firewall() {
    local rules
    rules="$(LC_ALL=C ufw status verbose)" || return 1
    grep -q '^Status: active' <<< "$rules" &&
        awk -v p="$NODE_PORT/tcp" -v ip="$PANEL_IP" '$1==p && $2=="ALLOW" && $NF==ip {ok=1}
            $1==p && $2=="ALLOW" && $4==ip {ok=1} END{exit !ok}' <<< "$rules" &&
        check_api_firewall
}

c_profile() {
    [ -n "$PROFILE" ] || return 1
    /usr/local/sbin/rw-configs.sh test selected
}

c_dns() {
    timeout 10 getent ahostsv4 example.com &&
        timeout 10 docker exec remnanode sh -c 'getent ahostsv4 example.com || getent hosts example.com'
}

c_disk() {
    local use
    use="$(df -P / | awk 'NR==2 {gsub("%","",$5); print $5}')"
    [ -n "$use" ] || return 0
    [ "$use" -lt 85 ]
}

c_conntrack() {
    local cur max
    cur="$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo "")"
    max="$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo "")"
    [ -n "$cur" ] && [ -n "$max" ] && [ "$max" -gt 0 ] || return 0
    [ $((cur * 100 / max)) -lt 70 ]
}

c_outbound() {
    [ "$MODE" = "dual" ] && [ -n "${IP2:-}" ] || return 0
    local ip
    ip="$(curl -4 -fsS --max-time 8 --interface "$IP2" https://ifconfig.io 2>/dev/null || true)"
    [ -n "$ip" ] && [ "$ip" = "$IP2" ]
}

c_restarts() {
    local n
    n="$(docker inspect -f '{{.RestartCount}}' remnanode 2>/dev/null || echo 0)"
    [ -n "$n" ] || return 0
    [ "$n" -lt 5 ]
}

c_cert() {
    local dir=/opt/remnanode/cert crt key cert_pub key_pub
    crt="$dir/fullchain.crt"; key="$dir/private.key"
    [ -n "$DOMAIN" ] && [ -s "$crt" ] && [ -s "$key" ] || return 1
    openssl x509 -in "$crt" -noout -checkend 604800 || return 1
    openssl verify -verify_hostname "$DOMAIN" -untrusted "$crt" "$crt" || return 1
    cert_pub="$(openssl x509 -in "$crt" -pubkey -noout)" || return 1
    key_pub="$(openssl pkey -in "$key" -passin pass: -pubout)" || return 1
    [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ]
}

c_caddy() {
    local end addr=127.0.0.1
    if [ "$PROFILE" = hy2 ] && [ "$MODE" = dual ]; then addr="$IP1"; fi
    end="$(timeout 8 openssl s_client -servername "$DOMAIN" -verify_hostname "$DOMAIN" -verify_return_error \
            -connect "$addr:$SELFSTEAL_PORT" </dev/null | openssl x509 -noout -enddate | cut -d= -f2)" || return 1
    [ -n "$end" ] && [ "$(date -d "$end" +%s)" -gt "$(($(date +%s) + 604800))" ]
}

run_check container "контейнер ноды не запущен" c_container
run_check port "API не слушается или порт занят другой службой" c_port "$NODE_PORT" tcp
run_check firewall "проверьте доступ к API только с адреса панели" c_firewall
run_check profile "проверьте выбранный профиль и результат xray -test" c_profile
run_check disk "на диске осталось менее 15%" c_disk
run_check conntrack "таблица conntrack заполнена более чем на 70%" c_conntrack
run_check restarts "контейнер перезапускался пять раз или больше" c_restarts
run_check dns "проверьте DNS хоста и контейнера" c_dns
[ "$MODE" != dual ] || run_check outbound "не подтверждён выход через второй IP" c_outbound
[ "$USE_SELFSTEAL" != yes ] || run_check caddy "проверьте Caddy, домен и срок сертификата" c_caddy
[ "$HYSTERIA" != yes ] || run_check cert "проверьте пару сертификат/ключ, домен и срок действия" c_cert
if [ "$FULL" = true ]; then
    [ "$PROFILE" = hy2 ] || run_check tcp "ожидается TCP-вход после назначения профиля в панели" c_port "$CONNECT_PORT" tcp
    [ "$HYSTERIA" != yes ] || run_check udp "ожидается UDP-вход после назначения профиля в панели" c_port "$CONNECT_PORT" udp
fi

stamp="$(date -u '+%FT%TZ')"
summary=ok
[ "${#problems[@]}" -eq 0 ] || summary=fail
scope=local; [ "$FULL" = false ] || scope=full
mkdir -p "$STATE_DIR" || exit 1
printf '%s %s %s\n' "$stamp" "$summary" "$scope" > "$STATE_DIR/last.$$" &&
    mv -f "$STATE_DIR/last.$$" "$STATE_DIR/last" || exit 1
if [ "$REPORT" = true ]; then
    if [ "$JSON" = true ]; then
        # В JSON попадают только фиксированные имена и состояния проверок.
        printf '{"time":"%s","status":"%s","scope":"%s","panel":"unverified","client":"unverified","checks":{' "$stamp" "$summary" "$scope"
        sep=""
        for line in "${RESULTS[@]}"; do
            IFS='|' read -r key st _ <<< "$line"
            printf '%s"%s":"%s"' "$sep" "$key" "$st"
            sep=,
        done
        printf '}}\n'
    else
        printf 'Проверка %s · %s · API TCP/%s\n' "$stamp" "$scope" "$NODE_PORT"
        for line in "${RESULTS[@]}"; do
            IFS='|' read -r key st label <<< "$line"
            if [ "$st" = ok ]; then printf '  [ok]   %s\n' "$key"
            else printf '  [FAIL] %s — %s\n' "$key" "$label"; fi
        done
        echo "Панель и клиент не проверены. Назначьте профиль, затем проверьте подписку и выход через ноду."
        [ "$FULL" = true ] || echo "После назначения проверьте порты командой nodego doctor --full --strict."
        [ ! -f /var/run/reboot-required ] || echo "Требуется перезагрузка"
    fi
    if [ "$STRICT" = true ] && [ "$summary" != ok ]; then exit 1; fi
    exit 0
fi

# --------------------------------------------------------------- таймер-режим
tg_send() {
    [ "$ALERTS" = "yes" ] && [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ] || return 0
    curl -fsS --max-time 10 -X POST \
        "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
        -d "chat_id=${TG_CHAT}" -d "disable_web_page_preview=true" \
        --data-urlencode "text=$1" >/dev/null 2>&1 || true
}

mkdir -p "$STATE_DIR"
old_state=""
[ -f "$STATE" ] && old_state="$(cat "$STATE")"

new_state=""
message=""
for line in "${RESULTS[@]}"; do
    IFS='|' read -r key st label <<< "$line"
    new_state+="${key}=${st}"$'\n'
    prev="$(printf '%s\n' "$old_state" | grep -m1 "^${key}=" | cut -d= -f2 || true)"
    if [ -n "$prev" ] && [ "$prev" != "$st" ]; then
        if [ "$st" = "fail" ]; then
            message+="🔴 ${label}"$'\n'
        else
            message+="🟢 восстановлено: ${key}"$'\n'
        fi
    fi
done

printf '%s' "$new_state" > "$STATE"

if [ -n "$message" ]; then
    tg_send "Remnawave Node
${message}
$(date '+%F %T')"
fi
exit 0
HEALTH_EOF
}

emit_configs() {
    cat <<'CONFIGS_EOF'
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
CONFIGS_EOF
}

# BEGIN ASSETS
asset_digest() {
    case "$1" in
        # start:sha
        docs/FAKEDNS.md) echo 5d8fe721d7df489653005507c9b9b4f24761589be65628d614d44a2fd520c7e9 ;;
        nodego.sh) echo 8d5cd1197b6bcbc6a1986f21604efa97185229a525a6637aeb8c71742bca6c55 ;;
        templates/blog/index.html) echo 0807591c7f77ca3dd540aa603c55b95c2519f21021939a166e6161dd5db00b92 ;;
        templates/dashboard/index.html) echo 0a424851378c5c4d1528e50fee5307ed9a7c66c72bd1db30ddd34656930c8564 ;;
        templates/docs/index.html) echo bf0f55c877f4b3f68270785ea3a9e18ed6e0e988c24f1b41249d99c4af229690 ;;
        templates/forum/index.html) echo 69ac48aa2c46511c207f1366a15bf69af1e3ac757cb95a6a8dc30c6ec1929fef ;;
        templates/hosting/index.html) echo 2b062b55ca6845a34d96c6a940e7214e709f5d21991c4aabaf4b7a5066503819 ;;
        templates/restaurant/index.html) echo 898b963d05c90686f71291ad19b8dc469220ff01288b3cf0eca95aac9a03ddba ;;
        templates/saas/index.html) echo 1c7df5f75bd62e0a615e698ba6654bf21d5f37f59be063c8c9d7858927e5945e ;;
        templates/shop/index.html) echo b663dd8ba2df03adb48a281627230edc2722de8a4c696ad63b40585d203cc4e4 ;;
        templates/studio/index.html) echo 147c8379a4b6a49e24efa16dd1e2c47ef6d6765c8a176835f076fe1dde196c1d ;;
        templates/travel/index.html) echo 7005f3b675b4846514da8678eb7c7bd06dda813eb7fc9e720149ac9e33f6c586 ;;
        # end:sha
        *) return 1 ;;
    esac
}
stage_asset() {
    local path=$1 expected dest
    expected="$(asset_digest "$path")" || die "В поставке отсутствует файл $path"
    dest="$ASSET_DIR/$path"
    mkdir -p "$(dirname "$dest")"
    if [ -f "$SCRIPT_DIR/$path" ]; then
        cp -- "$SCRIPT_DIR/$path" "$dest"
    else
        fetch "$RAW_BASE/$path" "$dest" || die "Не удалось загрузить $path. Используйте полный архив выпуска."
    fi
    printf '%s  %s\n' "$expected" "$dest" | sha256sum --status -c - || die "Контрольная сумма $path не совпадает. Запустите файлы из одного выпуска."
}
prepare_assets() {
    ASSET_DIR="$(mktemp -d)"
    trap 'rm -rf -- "$ASSET_DIR"' EXIT
    if [ -f "$SCRIPT_DIR/install.sh" ] && [ -f "${BASH_SOURCE[0]}" ] && [ "$SCRIPT_DIR/install.sh" -ef "${BASH_SOURCE[0]}" ]; then
        cp -- "$SCRIPT_DIR/install.sh" "$ASSET_DIR/install.sh"
    else
        # A script read from /dev/fd cannot be safely re-opened. Disable swap
        # management for this mode, rather than downloading a script as root.
        printf '%s\n' '#!/bin/bash' 'echo "Для swap запустите install.sh --swap-only из полного архива" >&2' 'exit 1' > "$ASSET_DIR/install.sh"
    fi
    stage_asset nodego.sh
    stage_asset docs/FAKEDNS.md
    if [ "$MANAGER_ONLY" = false ] && [ "$USE_SELFSTEAL" = yes ] && [ ! -f "$SELFSTEAL_DIR/Caddyfile" ]; then
        stage_asset "templates/$TEMPLATE/index.html"
    fi
    bash -n "$ASSET_DIR/nodego.sh"
}
install_manager() {
    local name
    if ! command -v python3 >/dev/null || ! command -v jq >/dev/null; then die "Для управления требуются python3 и jq"; fi
    install -d -m 755 /usr/local/share/remnanode /usr/local/bin /usr/local/sbin
    for name in backup node-update healthcheck configs; do
        "emit_${name//-/_}" > "$ASSET_DIR/rw-$name.sh"
        bash -n "$ASSET_DIR/rw-$name.sh"
    done
    for name in backup node-update healthcheck configs; do
        install -m 0755 "$ASSET_DIR/rw-$name.sh" "/usr/local/sbin/rw-$name.sh.next"
        mv -fT "/usr/local/sbin/rw-$name.sh.next" "/usr/local/sbin/rw-$name.sh"
    done
    install -m 0644 "$ASSET_DIR/docs/FAKEDNS.md" /usr/local/share/remnanode/FAKEDNS.md
    # The local swap subcommand uses exactly this version of the installer.
    install -m 0755 "$ASSET_DIR/install.sh" /usr/local/share/remnanode/swap.sh
    install -m 0755 "$ASSET_DIR/nodego.sh" /usr/local/bin/nodego.next
    mv -fT /usr/local/bin/nodego.next /usr/local/bin/nodego
    declare -f check_port_owner check_api_firewall hy2_ufw_status hy2_ufw_enable hy2_ufw_disable > /usr/local/sbin/rw-ufw.sh
    chmod 0644 /usr/local/sbin/rw-ufw.sh
    ok "Установлены nodego, локальная инструкция и программы обслуживания."
}
# END ASSETS

# 0. Диалог ещё не меняет систему и не пишет в журнал.
explicit() {
    local key
    for key in "$@"; do
        if [ -n "${EXPLICIT[$key]:-}" ]; then return 0; fi
    done
    return 1
}
stage_tip() {
    local message=""
    case "$1" in
        2.*) message="Поставим утилиты для проверки сертификатов, сети и конфигурации." ;;
        3.*) message="Проверим часы сервера. От них зависят сертификаты и расписания." ;;
        4.*) message="В контейнерах работают нода и, по выбору, сайт. Сохраним настройки Docker." ;;
        5.*) message="Применим только выбранные настройки. Изменения ядра видны всему VPS." ;;
        6.*) message="Проверим входящий и исходящий адреса. Обычно достаточно одного IP." ;;
        7.*) message="Проверим доступ SSH, адрес панели и публичные порты выбранных протоколов." ;;
        8.*) message="Запустим контейнер и проверим, что именно он слушает порт API." ;;
        9.*) message="Сайт и TLS-сертификат нужны только для выбранного режима." ;;
        10.*) message="Это DNS сервера. Настройки приложений и подписки останутся прежними." ;;
        11.*) message="Ручное обновление доступно всегда. Расписание включается отдельно." ;;
        12.*) message="Настроим диагностику и резервные копии для восстановления ноды." ;;
        13.*) message="Соберём JSON для панели и проверим его в Xray. Приватный ключ останется в файле." ;;
        14.*) message="Проверим службы. Клиентские порты могут ждать назначения профиля в панели." ;;
    esac
    if [ -n "$message" ]; then note "$message"; fi
}
begin_operation() {
    mkdir -p /run/lock
    exec 9>/run/lock/remnanode-ops.lock
    flock -n 9 || die "Уже выполняется другая операция с нодой."
    local current=""
    if [ -f "$ANSWERS_FILE" ]; then current="$(sha256sum "$ANSWERS_FILE")"; fi
    [ "$current" = "$INITIAL_STATE" ] || die "За время диалога параметры изменились. Запустите установщик заново."
    export RW_LOCK_HELD=1
    LOG_ACTIVE=true
    log "Начало операции $VERSION"
}

say "Remnanode Installer  $VERSION"
if [ "$DRY_RUN" = false ]; then
    [ "$(id -u)" -eq 0 ] || die "Нужны права root. Для просмотра используйте --dry-run."
    command -v apt-get >/dev/null || die "Поддерживаются Debian и Ubuntu."
fi
if [ "$SWAP_ONLY" = true ]; then
    [ "$DRY_RUN" = false ] || { note "Будет проверен только swap, режим $SWAP_SIZE"; exit 0; }
    confirm_install
    begin_operation
    hdr "swap"
    swap_section
    exit 0
fi
if [ "$MANAGER_ONLY" = true ]; then
    [ -s "$ANSWERS_FILE" ] || die "Не найдены настройки установленной ноды."
    note "Будут обновлены nodego, локальная справка и программы обслуживания. Службы и профиль останутся без изменений."
    [ "$DRY_RUN" = false ] || exit 0
    confirm_install
    begin_operation
    prepare_assets
    install_manager
    exit 0
fi
FREE_KB="$(df -Pk / | awk 'NR==2{print $4}')"
[ "${FREE_KB:-0}" -ge 2097152 ] || warn "Свободно меньше 2 ГБ, загрузка образов может не поместиться."
hdr "1. Режим и параметры подключения"
if explicit --hysteria --no-hysteria && ! explicit --profile; then
    if [ "$HYSTERIA" = yes ]; then PROFILE=mixed; else PROFILE=xhttp; fi
fi
if [ -z "$PROFILE" ]; then
    PROFILE=xhttp
    if [ "$HYSTERIA" = yes ]; then PROFILE=mixed; fi
    if [ "$ASSUME_YES" = false ]; then
        say "  1  XHTTP REALITY   • один вход TCP, подходит для обычной ноды"
        say "  2  XHTTP + HY2     • два входа TCP и UDP, требуется сертификат"
        say "  3  Hysteria2       • только UDP для клиентов, нужен сертификат"
        say "  4  gRPC REALITY    • совместимость с прежними клиентами"
        say "  5  RAW REALITY     • обычный TCP вместо XHTTP"
        mode_choice=""
        while :; do
            ask mode_choice "Номер режима" "$([ "$PROFILE" = mixed ] && echo 2 || echo 1)"
            case "$mode_choice" in
                1) PROFILE=xhttp ;; 2) PROFILE=mixed ;; 3) PROFILE=hy2 ;;
                4) PROFILE=grpc ;; 5) PROFILE=tcp ;;
                *) warn "Выберите номер от 1 до 5"; continue ;;
            esac
            break
        done
    fi
fi
case "$PROFILE" in
    xhttp|grpc|tcp) want_hy=no ;;
    mixed|hy2) want_hy=yes ;;
    *) die "Режимы --profile: xhttp, mixed, hy2, grpc, tcp" ;;
esac
if explicit --hysteria --no-hysteria && [ "$want_hy" != "$HYSTERIA" ]; then die "Флаги профиля и Hysteria2 противоречат друг другу."; fi
HYSTERIA=$want_hy
if [ "$ASSUME_YES" = false ] && [ "$ADVANCED" = false ]; then
    note "Обычно подходят API $NODE_PORT, порт клиентов $CONNECT_PORT и один IP. В дополнительных настройках есть сеть, DNS и обновления."
    more=""
    ask_yesno more "Открыть дополнительные настройки?" n
    if [ "$more" = yes ]; then ADVANCED=true; fi
fi
extra() { [ "$ASSUME_YES" = false ] && [ "$ADVANCED" = true ] && ! explicit "$@"; }
if extra --node-port --port; then ask NODE_PORT "Порт API из формы создания ноды" "$NODE_PORT"; fi
if extra --connect-port --xhttp-port --tcp-port --grpc-port; then ask CONNECT_PORT "Порт подключения клиентов" "$CONNECT_PORT"; fi
is_port "$NODE_PORT" && is_port "$CONNECT_PORT" && [ "$NODE_PORT" -ne "$CONNECT_PORT" ] || die "Укажите два разных порта от 1 до 65535."
if [ -n "$PANEL_PORT" ]; then is_port "$PANEL_PORT" || die "Некорректный --panel-port"; fi
note "В Remnawave откройте Nodes → Management → +. Сверьте Node Port ($NODE_PORT). Адрес панели нужен для ограничения доступа к API."
while ! is_host_ipv4 "${PANEL_IP%/32}"; do
    [ "$ASSUME_YES" = false ] || die "Укажите IPv4 панели через --panel-ip"
    ask PANEL_IP "IPv4 панели, например 192.0.2.10" ""
done
if [ "$DRY_RUN" = false ] || [ -n "$SECRET_KEY" ]; then
    if [ -z "$SECRET_KEY" ]; then
        [ "$ASSUME_YES" = false ] || die "Для --yes нужен --secret-key-file"
        note "Скопируйте SECRET_KEY из формы этой ноды. При вставке символы не видны."
        while :; do
            read -rs -p "SECRET_KEY " SECRET_KEY || die "Ввод завершён"
            SECRET_KEY="${SECRET_KEY%$'\r'}"
            echo
            secret_key_valid "$SECRET_KEY" && break
            warn "Проверьте ключ из панели и вставьте снова."
        done
    fi
    secret_key_valid "$SECRET_KEY" || die "Проверьте ключ из панели. Не добавляйте кавычки и пробелы."
    ok "Ключ ноды принят"
fi
if [ -n "$CERT_DIR" ]; then
    [ "$HYSTERIA" = yes ] || die "--cert-dir применяется к Hysteria2"
    [[ "$CERT_DIR" =~ ^/[a-zA-Z0-9._/-]+$ ]] || die "Для --cert-dir нужен абсолютный путь без пробелов"
    if [ "$PROFILE" = hy2 ] && ! explicit --selfsteal; then USE_SELFSTEAL=no; fi
fi
if [ "$PROFILE" = hy2 ]; then
    note "Hysteria2 использует TLS. Caddy может получить сертификат и обслуживать сайт на TCP, пока VPN занимает UDP."
    if [ "$ASSUME_YES" = false ] && [ -z "$CERT_DIR" ] && ! explicit --selfsteal --no-selfsteal; then
        ask_yesno USE_SELFSTEAL "Использовать Caddy для сертификата и сайта?" "$USE_SELFSTEAL"
    fi
    if [ "$USE_SELFSTEAL" = yes ]; then SELFSTEAL_PORT=$CONNECT_PORT; fi
elif extra --selfsteal --no-selfsteal; then
    note "При Selfsteal локальный Caddy отдаёт сайт на вашем домене для обычных браузеров."
    ask_yesno USE_SELFSTEAL "Настроить сайт Caddy?" "$USE_SELFSTEAL"
fi
if [ "$HYSTERIA" = yes ]; then
    if [ "$USE_SELFSTEAL" = no ] && [ -z "$CERT_DIR" ] && [ "$ASSUME_YES" = false ]; then
        ask CERT_DIR "Каталог fullchain.crt и private.key (продление на вашей стороне)" ""
    fi
    if [ -n "$CERT_DIR" ]; then
        [[ "$CERT_DIR" =~ ^/[a-zA-Z0-9._/-]+$ ]] && [ -s "$CERT_DIR/fullchain.crt" ] && [ -s "$CERT_DIR/private.key" ] || die "Укажите --cert-dir с файлами fullchain.crt и private.key"
        CERT_SOURCE=external
    elif [ "$USE_SELFSTEAL" = yes ]; then CERT_SOURCE=caddy
    else die "Требуется Caddy или --cert-dir для Hysteria2"; fi
else CERT_SOURCE=none; CERT_DIR=""; fi
if [ "$USE_SELFSTEAL" = yes ] || [ "$HYSTERIA" = yes ]; then
    note "Домен должен совпадать с сертификатом. Для автоматического выпуска направьте DNS-записи домена на этот VPS."
    while ! is_domain "$DOMAIN"; do
        [ "$ASSUME_YES" = false ] || die "Укажите корректный --domain"
        ask DOMAIN "Ваш домен, например node.example.com" ""
    done
fi
PRESET_MANIFEST=$(cat <<'PRESETS'
# key|краткое описание (показывается в меню установки и в nodego)
# Правки здесь сразу видны в установщике — код менять не нужно.
# Каждый шаблон — самостоятельный интерактивный сайт в одном index.html:
# без CDN, внешних шрифтов и трекеров, работает и по HTTPS, и локально.
shop|магазин керамики — каталог, фильтры, корзина, оформление заказа
studio|дизайн-студия — кейсы, услуги, форма заявки
saas|SaaS-лендинг — калькулятор тарифов, FAQ, демо
docs|документация API — поиск, примеры в табах, тёмная тема
blog|журнал об архитектуре — статьи, теги, архив, чтение
dashboard|аналитика — вход и дашборд: графики, таблица, экспорт CSV
restaurant|ресторан — меню, вино, бронь столика с календарём
travel|гид по северу — фильтры направлений, маршруты, калькулятор
forum|форум сообщества — голоса, треды, ответы, новые темы
hosting|VPS-провайдер — конфигуратор цены, карта регионов, деплой
PRESETS
)
if [ "$USE_SELFSTEAL" = yes ]; then
    is_port "$SELFSTEAL_PORT" || die "Некорректный порт Caddy"
    if [ "$PROFILE" != hy2 ] && [ "$SELFSTEAL_PORT" -eq "$CONNECT_PORT" ]; then die "Порт локального сайта совпадает с клиентским."; fi
    if [ "$NODE_PORT" -eq "$SELFSTEAL_PORT" ] || [ "$NODE_PORT" -eq 80 ] || [ "$CONNECT_PORT" -eq 80 ] || [ "$SELFSTEAL_PORT" -eq 80 ]; then die "Порты API, Caddy и клиентов конфликтуют."; fi
    if extra --template && [ ! -e "$SELFSTEAL_DIR/Caddyfile" ]; then
    note "Это оформление сайта. Оно не влияет на настройки клиента."
    TEMPLATE_KEYS=()
    TEMPLATE_DESCS=()
    # Список встроен в выпуск для работы без доступа в интернет.
    while IFS='|' read -r _tk _td; do
        _tk="${_tk%$'\r'}"
        [ -z "$_tk" ] && continue
        case "$_tk" in \#*) continue ;; esac
        TEMPLATE_KEYS+=("$_tk")
        TEMPLATE_DESCS+=("${_td:-$_tk}")
    done <<< "$PRESET_MANIFEST"
    unset _tk _td
    if [ "${#TEMPLATE_KEYS[@]}" -eq 0 ]; then
        TEMPLATE_KEYS=(shop)
        TEMPLATE_DESCS=("магазин керамики — каталог, фильтры, корзина")
    fi

    # Совместимость со старым answers.env: там мог остаться ключ из прежнего
    # набора шаблонов. Молча подставляем ближайший по смыслу сайт,
    # иначе повторная установка упала бы на «неизвестный шаблон».
    _tvalid=false
    for k in "${TEMPLATE_KEYS[@]}"; do [ "$k" = "$TEMPLATE" ] && _tvalid=true; done
    if [ "$_tvalid" != true ]; then
        _old="$TEMPLATE"
        case "$TEMPLATE" in
            startup)                                 TEMPLATE=saas ;;
            agency|portfolio|landing)                TEMPLATE=studio ;;
            wiki|paste|git)                          TEMPLATE=docs ;;
            analytics|auth|mail|chat|calendar|notes)  TEMPLATE=dashboard ;;
            tasks|crm|hr|edu|quiz|crypto|finance)     TEMPLATE=dashboard ;;
            news|torrent|music|video|cinema)          TEMPLATE=blog ;;
            podcast|radio|hotel|photos|gallery)       TEMPLATE=travel ;;
            fitness|health|law|insurance|realestate)  TEMPLATE=shop ;;
            auto|logistics|speedtest)                 TEMPLATE=hosting ;;
            status|503|cdn|cloud)                     TEMPLATE=hosting ;;
            *)                                       TEMPLATE="${TEMPLATE_KEYS[0]}" ;;
        esac
        note "шаблон «$_old» из прежнего набора заменён на «$TEMPLATE»"
        unset _old 2>/dev/null || true
    fi
    unset _tvalid 2>/dev/null || true
    for i in "${!TEMPLATE_KEYS[@]}"; do
        printf "    %2d) %-12s — %s\n" "$((i+1))" "${TEMPLATE_KEYS[$i]}" "${TEMPLATE_DESCS[$i]}"
    done

    if [ "$ASSUME_YES" = false ]; then
        while true; do
            read -r -p "$(echo -e "  ${C_BLD}Выбор [1-${#TEMPLATE_KEYS[@]}]${C_OFF} [${TEMPLATE}]: ")" tsel || die "Ввод завершён"
            [ -z "$tsel" ] && break
            if [[ "$tsel" =~ ^[0-9]+$ ]]; then
                # 10#: иначе ввод «010» bash читает как восьмеричное 8.
                tsel=$((10#$tsel))
                if [ "$tsel" -ge 1 ] && [ "$tsel" -le "${#TEMPLATE_KEYS[@]}" ]; then
                    TEMPLATE="${TEMPLATE_KEYS[$((tsel-1))]}"
                    break
                fi
            fi
            warn "Введите число от 1 до ${#TEMPLATE_KEYS[@]}"
        done
    fi

    valid=false
    for k in "${TEMPLATE_KEYS[@]}"; do [ "$k" = "$TEMPLATE" ] && valid=true; done
    [ "$valid" = true ] || die "Неизвестный шаблон '$TEMPLATE'. Допустимо: ${TEMPLATE_KEYS[*]}"
    fi
    if ! [[ "$TEMPLATE" =~ ^[a-z0-9_-]+$ ]] || ! grep -q "^$TEMPLATE|" <<< "$PRESET_MANIFEST"; then
        die "Неизвестный шаблон сайта. См. templates/manifest.tsv"
    fi
    ok "Оформление сайта — $TEMPLATE"
fi

if extra --dual-ip --two-ip --one-ip --ip2; then
    note "Для второго IP нужны отдельный адрес от провайдера и проверка правил маршрутизации."
    ask_yesno DUAL_IP "Использовать два IP?" "$DUAL_IP"
fi
if [ "$DUAL_IP" = "yes" ]; then
    DETECTED_IP1="$(detect_primary_ip)"

    # Входящий (основной) IP: по умолчанию — автоопределённый, но его всегда
    # можно заменить на докупленный адрес: клиенты будут входить на него,
    # а выходить нода будет через IP2.
    if [ -z "$IP1" ] || ! is_ipv4 "$IP1"; then
        IP1="$DETECTED_IP1"
    fi

    if extra --ip1; then
        while true; do
            ask IP1 "IP для входа (на него подключаются клиенты)" "${IP1:-$DETECTED_IP1}"
            is_ipv4 "$IP1" && break
            warn "Некорректный IPv4: '$IP1'"
        done
    fi

    if ! is_ipv4 "$IP1"; then
        die "Укажите корректный --ip1"
    fi
    ok "Основной IP (вход): $IP1"
    [ -n "$DETECTED_IP1" ] && [ "$IP1" != "$DETECTED_IP1" ] \
        && note "автоопределённый IP сервера: $DETECTED_IP1 (вход переназначен на $IP1)"

    # IP входа должен быть настроен на машине, иначе нода не сможет его слушать
    if ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -qx "$IP1"; then
        ok "IP $IP1 найден на интерфейсе сервера"
    else
        warn "IP $IP1 НЕ найден на интерфейсах этого сервера"
        note "вход на него не заработает, пока адрес не назначен:"
        note "  ip addr add $IP1/32 dev <интерфейс>   # или настройка у провайдера/в облаке"
        die "Назначьте входящий адрес интерфейсу и повторите запуск."
    fi

    if [ -z "$IP2" ] || ! is_host_ipv4 "$IP2"; then
        while true; do
            ask IP2 "IP для выхода (через него нода ходит в интернет)" "${IP2:-$DETECTED_IP1}"
            is_host_ipv4 "$IP2" && break
            warn "Некорректный IPv4: '$IP2' — нужен адрес хоста без маски (например 198.51.100.5)"
            [ "$ASSUME_YES" = true ] && die "Укажите корректный --ip2"
        done
    fi
    [ "$IP2" = "$IP1" ] && die "IP входа и выхода совпадают"
    ok "Дополнительный IP (выход): $IP2"
    note "домен selfsteal будет привязан к $IP1 (вход), трафик в интернет пойдёт с $IP2."
else
    ok "Один IP: вход и выход через один адрес"
fi

if extra --dns --no-dns; then
    note "AdGuard меняет DNS всей ОС. FakeDNS в клиенте настраивается отдельно."
    ask_yesno USE_DNS "Использовать AdGuard DoT на VPS?" "$USE_DNS"
fi
if extra --autoupdate --no-autoupdate; then
    note "Обновление может ненадолго прервать подключения. Ручное обновление доступно всегда."
    ask_yesno AUTO_UPDATE "Проверять обновления ноды ежедневно?" "$AUTO_UPDATE"
fi
if extra --alerts --no-alerts --tg-token --tg-chat; then
    ask_yesno ALERTS "Уведомлять в Telegram о сбоях и восстановлении?" "$ALERTS"
fi
if extra --tuning --skip-tuning --tune; then
    note "Профиль для выделенного VPS затрагивает ядро всей системы. На общем сервере сохраните текущие настройки."
    tune_auto=""
    ask_yesno tune_auto "Подобрать настройки сети для выделенного VPS?" n
    if [ "$tune_auto" = yes ]; then TUNING=auto; fi
fi
if [ "$ALERTS" = "yes" ]; then
    say ""
    note "1) Создайте бота у @BotFather → получите токен вида 123456789:AA..."
    note "2) Напишите боту любое сообщение, затем узнайте chat_id:"
    note "   curl -s \"https://api.telegram.org/bot<ТОКЕН>/getUpdates\" | grep -o '\"id\":[-0-9]*' | head -1"
    while [ -z "$TG_TOKEN" ] || ! [[ "$TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]]; do
        [ "$ASSUME_YES" = true ] && die "Укажите корректный --tg-token"
        read -rs -p "Токен бота (ввод скрыт) " TG_TOKEN || die "Ввод завершён"
        echo
        [[ "$TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]] || warn "Формат токена: 123456789:AA..."
    done
    while [ -z "$TG_CHAT" ] || ! [[ "$TG_CHAT" =~ ^-?[0-9]+$ ]]; do
        [ "$ASSUME_YES" = true ] && die "Укажите корректный --tg-chat"
        ask TG_CHAT "chat_id получателя" "${TG_CHAT:-}"
        [[ "$TG_CHAT" =~ ^-?[0-9]+$ ]] || warn "chat_id — это число (для канала с минусом)"
    done
    ok "Алерты включены (chat_id: $TG_CHAT)"
else
    note "Алерты выключены"
fi

hdr "План изменений"
say "  Профиль  $PROFILE · порт клиентов $CONNECT_PORT · API $NODE_PORT для $PANEL_IP"
say "  Caddy  $USE_SELFSTEAL · сертификат HY2  $CERT_SOURCE · Hysteria2  $HYSTERIA"
if [ "$USE_SELFSTEAL" = yes ]; then say "  Сайт  $DOMAIN · TCP 80 и HTTPS $SELFSTEAL_PORT · оформление $TEMPLATE"; fi
say "  Два IP  $DUAL_IP · AdGuard  $USE_DNS · Telegram  $ALERTS · расписание обновлений  $AUTO_UPDATE"
say "  Тюнинг  $TUNING · обновление пакетов ОС  $UPGRADE_SYSTEM"
if [ "$SKIP_FIREWALL" = true ]; then warn "UFW пропущен. Ограничьте порт API адресом панели самостоятельно."; else note "Проверим SSH и настроим UFW для выбранных портов."; fi
if [ -e "$NODE_DIR/.env" ] || [ -e "$NODE_DIR/docker-compose.yml" ]; then
    if [ ! -s "$NODE_DIR/.env" ] || [ ! -s "$NODE_DIR/docker-compose.yml" ] || [ ! -s "$ANSWERS_FILE" ]; then
        die "Неполная или сторонняя нода. Сначала сохраните и сверьте .env, Compose и ответы."
    fi
    verify_saved_node_env || die "Запись остановлена. Порт или ключ в .env отличаются от сохранённых ответов либо есть дополнительные поля. Сверьте рабочую ноду и answers.env. Не заменяйте .env вслепую."
    if [ "${OLD[SCHEMA]:-}" != 2 ]; then
        warn "Проверьте фактический исходящий IPv4 панели перед переносом. В старых ответах может остаться прежний адрес."
    fi
    if [ -f "$STATE_DIR/managed.sha256" ] && ! sha256sum --status -c "$STATE_DIR/managed.sha256"; then
        die "Обнаружена ручная правка .env ноды. Сверьте её с answers.env до применения."
    fi
    if [ "$SCHEMA" = 2 ] && [ ! -f "$STATE_DIR/configs/.active" ] && [ ! -f "$STATE_DIR/first-run.incomplete" ] && [ -z "$PROFILE_FROM" ]; then
        die "Отсутствуют метаданные профиля. Укажите --profile-from с проверенным экспортом."
    fi
fi
if [ "$SCHEMA" != 2 ] && { [ -d "$STATE_DIR/configs" ] || [ -e "$NODE_DIR/.env" ]; } && [ -z "$PROFILE_FROM" ]; then
    if [ "$ASSUME_YES" = false ]; then
        note "Для сохранения ключей экспортируйте активный Config Profile из панели в приватный файл на VPS."
        ask PROFILE_FROM "Путь к файлу экспорта" ""
    fi
    [ -n "$PROFILE_FROM" ] || die "Для миграции нужен --profile-from. Обновить только меню можно с --manager-only."
fi
if [ -n "$PROFILE_FROM" ]; then
    [ -s "$PROFILE_FROM" ] || die "Файл --profile-from не найден или пуст."
    note "Источник ключей и тегов — предоставленный экспорт панели. Профиль в панели не изменится."
fi
FROM_ARGS=()
if [ -n "$PROFILE_FROM" ]; then FROM_ARGS=(--from "$PROFILE_FROM"); fi
check_proposed_profile() {
    emit_configs | RW_STATE_DIR="$STATE_DIR" RW_PLAN_PROFILE="$PROFILE" RW_PLAN_CONNECT_PORT="$CONNECT_PORT" \
        RW_PLAN_DOMAIN="$DOMAIN" RW_PLAN_HYSTERIA="$HYSTERIA" RW_PLAN_SELFSTEAL_PORT="$SELFSTEAL_PORT" \
        RW_PLAN_USE_SELFSTEAL="$USE_SELFSTEAL" bash -s -- check "${FROM_ARGS[@]}"
}
if command -v python3 >/dev/null && command -v openssl >/dev/null; then
    check_proposed_profile || die "Проверьте выбранный профиль и локальный экспорт."
else
    note "Проверка экспорта отложена до установки Python 3 и OpenSSL."
fi
network_preflight
for k in NODE_PORT CONNECT_PORT PROFILE DOMAIN USE_DNS DUAL_IP AUTO_UPDATE ALERTS; do
    if [[ -v "OLD[$k]" && "${OLD[$k]}" != "${!k}" ]]; then note "$k   ${OLD[$k]} → ${!k}"; fi
done
if [ -e "$NODE_DIR/.env" ]; then warn "При смене параметров контейнера возможен краткий перерыв. Предыдущие настройки будут сохранены."; fi
if [ -e /etc/cron.d/remnawave-maintenance ]; then
    note "Если задание очистки общих журналов Docker совпадает с версией 1.3.5, оно будет перенесено в снимок."
fi
if [ "$USE_SELFSTEAL" = yes ]; then
    if [ ! -e "$SELFSTEAL_DIR/Caddyfile" ] && {
        [ -e "$SELFSTEAL_DIR/.env" ] || [ -e "$SELFSTEAL_DIR/docker-compose.yml" ] || [ -e "$SELFSTEAL_DIR/html/index.html" ]
    }; then
        die "Найден сайт без Caddyfile. Восстановите файл до установки. Данные не изменены."
    fi
    if [ -e "$SELFSTEAL_DIR/Caddyfile" ]; then
        [ -f "$SELFSTEAL_DIR/docker-compose.yml" ] && [ -f "$SELFSTEAL_DIR/.env" ] \
            || die "Неполный существующий selfsteal: нужны compose и .env. Автоматическая перезапись запрещена."
        if ! grep -qxF "SELF_STEAL_DOMAIN=$DOMAIN" "$SELFSTEAL_DIR/.env" \
            || ! grep -qxF "SELF_STEAL_PORT=$SELFSTEAL_PORT" "$SELFSTEAL_DIR/.env"; then
            die "Домен/порт существующего selfsteal отличаются. Сначала согласуйте Caddyfile, compose и .env вручную."
        fi
        warn "Существующий selfsteal сохраняется целиком, включая дополнительные сайты. --template не применяется."
    fi
fi

plan_tuning
if [ "$SWAP_EXPLICIT" = true ]; then note "Запрошено изменение swap ($SWAP_SIZE)."; fi
if [ "$HYSTERIA" = yes ] && [ "$CERT_SOURCE" = external ] && command -v openssl >/dev/null; then
    openssl verify -purpose sslserver -verify_hostname "$DOMAIN" -untrusted "$CERT_DIR/fullchain.crt" "$CERT_DIR/fullchain.crt" >/dev/null || die "Сертификат не соответствует домену или цепочка неполна"
    _cert_pub="$(openssl x509 -in "$CERT_DIR/fullchain.crt" -pubkey -noout)" || die "Не читается сертификат"
    _key_pub="$(openssl pkey -in "$CERT_DIR/private.key" -passin pass: -pubout)" || die "Не читается ключ"
    [ -n "$_key_pub" ] && [ "$_key_pub" = "$_cert_pub" ] || die "Сертификат и ключ не составляют пару"
    unset _cert_pub _key_pub
fi
if installation_unchanged; then
    ok "Изменений нет. Пакеты, файлы и службы останутся как есть."
    if [ "$DRY_RUN" = false ]; then
        note "Проверяю API и профиль. Для повторного применения используйте --repair."
        wait_service remnanode "$NODE_PORT" 3 || die "API недоступен. Проверьте nodego doctor."
        /usr/local/sbin/rw-configs.sh test selected || die "Проверьте профиль и контейнер."
        note "Проверка всех служб — nodego doctor --strict."
    fi
    exit 0
fi
if [ "$DRY_RUN" = true ]; then
    note "Предпросмотр завершён. Применение, внешняя сеть, проверка ACME и запуск контейнеров пропущены."
    exit 0
fi
confirm_install
begin_operation
if [ -f "$SCRIPT_DIR/nodego.sh" ] || command -v curl >/dev/null; then prepare_assets; fi
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

# ============================================================================
# Проверка сети и DNS
# ============================================================================
if [ "$SKIP_NETCHECK" = true ]; then
    hdr "Проверка сети и DNS"
    warn "Пропущено (--skip-netcheck)"
else
    net_check
fi

# ============================================================================
# 2. Зависимости
# ============================================================================
hdr "2. Зависимости"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
if [ "$UPGRADE_SYSTEM" = true ]; then
    apt-get upgrade -y -qq \
        -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold || die "apt upgrade завершился с ошибкой"
fi
apt-get install -y -qq \
    curl ca-certificates openssl jq python3 logrotate dnsutils \
    iptables iproute2 util-linux || die "Не удалось установить базовые пакеты"
if [ "$SKIP_FIREWALL" = false ] && ! command -v ufw >/dev/null; then
    apt-get install -y -qq ufw || die "Не удалось установить UFW"
fi
ok "Базовые пакеты готовы"
check_proposed_profile || die "Неверные параметры профиля."

# ============================================================================
# 3. Время и NTP
# ============================================================================
hdr "3. Время и синхронизация"
timedatectl show -p Timezone -p NTPSynchronized 2>/dev/null || note "Проверьте синхронизацию часов у провайдера."

hdr "4. Docker"
if command -v docker >/dev/null; then
    docker info >/dev/null 2>&1 || die "Docker установлен, но недоступен. Проверьте службу Docker и повторите запуск."
    docker compose version >/dev/null 2>&1 || die "Установите Compose v2 для уже установленного Docker."
else
    # shellcheck disable=SC1091
    . /etc/os-release
    case "$ID" in ubuntu|debian) ;; *) die "Для $ID установите Docker Engine и Compose самостоятельно." ;; esac
    install -d -m 0755 /etc/apt/keyrings
    docker_src=/etc/apt/sources.list.d/remnanode-docker.list
    docker_key=/etc/apt/keyrings/remnanode-docker.asc
    if [ -e "$docker_src" ] || [ -e "$docker_key" ]; then
        warn "Сохранены настройки уже добавленного репозитория Docker"
    else
        fetch "https://download.docker.com/linux/$ID/gpg" "$docker_key"
        chmod 644 "$docker_key"
        printf 'deb [arch=%s signed-by=%s] https://download.docker.com/linux/%s %s stable\n' \
            "$(dpkg --print-architecture)" "$docker_key" "$ID" "$VERSION_CODENAME" > "$docker_src"
    fi
    apt-get update -qq
    apt-get install --no-remove -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
    systemctl enable --now docker
    docker info >/dev/null || die "Docker не запустился"
fi
ok "Compose $(docker compose version --short)"
DOCKER_BIN="$(command -v docker || true)"
[ -n "$DOCKER_BIN" ] || DOCKER_BIN="/usr/bin/docker"
note "docker: $DOCKER_BIN"

# Ротация задаётся в Compose для каждого нашего сервиса.

# ============================================================================
# 5. Тюнинг системы
# ============================================================================
if [ -z "${ASSET_DIR:-}" ]; then prepare_assets; fi
begin_snapshot
if [ ! -f "$ANSWERS_FILE" ]; then : > "$STATE_DIR/first-run.incomplete"; fi
install_manager
# сохраняем ответы для повторного запуска
umask 077
cat > "$OPS_DIR/answers.new" <<EOF
SCHEMA='2'
USE_UFW=$(env_quote "$USE_UFW")
PROFILE=$(env_quote "$PROFILE")
CERT_SOURCE=$(env_quote "$CERT_SOURCE")
CERT_DIR=$(env_quote "$CERT_DIR")
# Сгенерировано remnawave node installer v$VERSION $(date '+%F %T')
PANEL_IP=$(env_quote "$PANEL_IP")
PANEL_PORT=$(env_quote "$PANEL_PORT")
NODE_PORT=$(env_quote "$NODE_PORT")
SECRET_KEY=$(env_quote "$SECRET_KEY")
CONNECT_PORT=$(env_quote "$CONNECT_PORT")
HYSTERIA=$(env_quote "$HYSTERIA")
USE_SELFSTEAL=$(env_quote "$USE_SELFSTEAL")
DOMAIN=$(env_quote "$DOMAIN")
SELFSTEAL_PORT=$(env_quote "$SELFSTEAL_PORT")
TEMPLATE=$(env_quote "$TEMPLATE")
DUAL_IP=$(env_quote "$DUAL_IP")
IP1=$(env_quote "$IP1")
IP2=$(env_quote "$IP2")
USE_DNS=$(env_quote "$USE_DNS")
AUTO_UPDATE=$(env_quote "$AUTO_UPDATE")
SWAP_SIZE=$(env_quote "$SWAP_SIZE")
ALERTS=$(env_quote "$ALERTS")
TG_TOKEN=$(env_quote "$TG_TOKEN")
TG_CHAT=$(env_quote "$TG_CHAT")
EOF
chmod 600 "$OPS_DIR/answers.new"
mv -fT "$OPS_DIR/answers.new" "$ANSWERS_FILE"
umask 022   # дальше создаём каталоги/файлы с обычными правами

hdr "5. Тюнинг системы"
if [ "$SWAP_EXPLICIT" = true ]; then swap_section; fi
apply_tuning

# ============================================================================
# 6. Сеть: схема с одним или двумя IP
# ============================================================================
hdr "6. Сеть"
network_preflight apply
_net_tmp="$(mktemp "$STATE_DIR/network.XXXXXXXX")"
network_helper > "$_net_tmp"
if ! bash "$_net_tmp" --install <(network_candidate); then
    rm -f "$_net_tmp"
    die "Ошибка настройки маршрутов. Проверьте net.env, net.owned и ip rule."
fi
rm -f "$_net_tmp"
ok "Схема сети применена"

# ============================================================================
# 7. Firewall
# ============================================================================
hdr "7. Firewall"
declare -f check_port_owner check_api_firewall hy2_ufw_status hy2_ufw_enable hy2_ufw_disable \
    > /usr/local/sbin/rw-ufw.sh
chmod 0644 /usr/local/sbin/rw-ufw.sh
network_firewall
if [ "$DUAL_IP" = yes ] && [ "$SKIP_FIREWALL" != true ]; then
    /usr/local/sbin/rw-secondary-ip.sh || die "Не удалось проверить маршруты после включения UFW."
fi

# ============================================================================
# 8. Remnawave Node
# ============================================================================
hdr "8. Remnawave Node"
mkdir -p "$NODE_DIR" /var/log/remnanode "$NODE_DIR/cert"
chmod 700 "$NODE_DIR/cert"
# Снимок создан до изменения ответов и сетевых настроек.
backup "$NODE_DIR/docker-compose.yml"; backup "$NODE_DIR/.env"

NODE_CHANGED=true
umask 077
cat > "$NODE_DIR/.env.new" <<EOF
### NODE ###
NODE_PORT=$NODE_PORT
SECRET_KEY=$SECRET_KEY
EOF
chmod 600 "$NODE_DIR/.env.new"
mv -fT "$NODE_DIR/.env.new" "$NODE_DIR/.env"
umask 022

if [ ! -f "$NODE_DIR/docker-compose.yml" ]; then
# export:node-compose
cat > "$NODE_DIR/docker-compose.yml" <<EOF
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: $NODE_IMAGE # managed-node-image
    restart: always
    network_mode: host
    # даём Xray время корректно закрыть сессии при stop/restart
    stop_grace_period: 30s
    env_file:
      - .env
    volumes:
      - /var/log/remnanode:/var/log/remnanode
      # сертификат selfsteal для Hysteria2 (TLS-инбаунд внутри Xray);
      # синхронизирует rw-cert-sync.timer, без Hysteria2 просто лежит рядом
      - ./cert:/etc/remnanode/cert:ro
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
EOF
    # export:end
fi
( cd "$NODE_DIR" && compose config -q ) || die "Проверьте сохранённый Compose для ноды."
ok "docker-compose.yml и .env созданы в $NODE_DIR"

cat > /etc/systemd/system/remnanode.service <<EOF
[Unit]
Description=Remnawave Node (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target docker.service
ConditionPathExists=$NODE_DIR/docker-compose.yml

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=$NODE_DIR
ExecStart=$DOCKER_BIN compose up -d
ExecReload=$DOCKER_BIN compose up -d
ExecStop=$DOCKER_BIN compose down
TimeoutStartSec=300
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF

note "Запускаю ноду…"
if ! start_node; then
    die "Нода не запустилась или API $NODE_PORT не слушает. Смотрите: docker compose -f $NODE_DIR/docker-compose.yml logs"
fi
systemctl daemon-reload
systemctl enable remnanode.service >/dev/null 2>&1 || die "Не удалось включить автозапуск ноды"
ok "Нода запущена, автозагрузка включена (remnanode.service)"

# ============================================================================
# 9. Caddy selfsteal
# ============================================================================
if [ "$USE_SELFSTEAL" = "yes" ]; then
    hdr "9. Caddy selfsteal"
    mkdir -p "$SELFSTEAL_DIR/html" "$SELFSTEAL_DIR/logs"
    HAS_CERT=false
    if [ -f "$SELFSTEAL_DIR/ssl/fullchain.crt" ] && [ -f "$SELFSTEAL_DIR/ssl/private.key" ]; then
        HAS_CERT=true
    fi
    # Не разбираем произвольные site-блоки: сохраняем также mounts/imports/контент.
    if [ ! -e "$SELFSTEAL_DIR/Caddyfile" ]; then
    backup "$SELFSTEAL_DIR/docker-compose.yml"; backup "$SELFSTEAL_DIR/.env"

    # --- сайт-заглушка ----------------------------------------------------
    install -m 0644 "$ASSET_DIR/templates/$TEMPLATE/index.html" "$SELFSTEAL_DIR/html/index.html"
    ok "Сайт-заглушка: $TEMPLATE → $SELFSTEAL_DIR/html/index.html"

    # --- .env -------------------------------------------------------------
    cat > "$SELFSTEAL_DIR/.env" <<EOF
SELF_STEAL_DOMAIN=$DOMAIN
SELF_STEAL_PORT=$SELFSTEAL_PORT
EOF

    # --- Caddyfile --------------------------------------------------------
    # export:caddyfile
    cat > "$SELFSTEAL_DIR/Caddyfile" <<'EOF'
{
	https_port {$SELF_STEAL_PORT}
	default_bind 127.0.0.1
	auto_https disable_redirects
	admin off
	servers {
		protocols h1 h2
	}
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
		format json
	}
}

http://{$SELF_STEAL_DOMAIN} {
	bind __BIND_IP__
	redir https://{$SELF_STEAL_DOMAIN}{uri} permanent
	log {
		output file /var/log/caddy/redirect.log {
			roll_size 5MB
			roll_keep 3
		}
	}
}

https://{$SELF_STEAL_DOMAIN} {
	encode gzip
	header {
		-Server
		X-Content-Type-Options "nosniff"
		X-Frame-Options "SAMEORIGIN"
		X-XSS-Protection "1; mode=block"
		Referrer-Policy "strict-origin-when-cross-origin"
	}
	root * /var/www/html
	try_files {path} /index.html
	file_server
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
	}
}

:{$SELF_STEAL_PORT} {
	tls internal
	respond 204
	log off
}

:80 {
	bind __BIND_IP__
	respond 204
	log off
}
EOF

    # export:end

    # Привязываем публичный :80 к основному IP (в схеме с двумя IP — только вход)
    sed -i "s|__BIND_IP__|$BIND_IP|g" "$SELFSTEAL_DIR/Caddyfile"
    if [ "${PROFILE:-}" = hy2 ]; then
        sed -i "s|default_bind 127.0.0.1|default_bind $BIND_IP|" "$SELFSTEAL_DIR/Caddyfile"
    fi
    note "Caddy :80 слушает $BIND_IP"

    # --- compose ----------------------------------------------------------
    # export:selfsteal-compose
    cat > "$SELFSTEAL_DIR/docker-compose.yml" <<EOF
services:
  caddy:
    image: $CADDY_IMAGE
    container_name: selfsteal
    restart: unless-stopped
    network_mode: host
    stop_grace_period: 15s
    # Caddyfile использует {\$SELF_STEAL_DOMAIN}/{\$SELF_STEAL_PORT} — переменные
    # должны быть в окружении контейнера, иначе шаблон раскроется в пустоту.
    env_file:
      - .env
    environment:
      SELF_STEAL_DOMAIN: "$DOMAIN"
      SELF_STEAL_PORT: "$SELFSTEAL_PORT"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./html:/var/www/html:ro
      - ./ssl:/etc/caddy/ssl:ro
      - ./logs:/var/log/caddy
      - selfsteal_data:/data
      - selfsteal_config:/config
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

volumes:
  selfsteal_data:
  selfsteal_config:
EOF
    # export:end

    fi  # новый selfsteal; существующий стек не перезаписываем

    # Готовый сертификат в ./ssl (выпущен вручную или через acme.sh) подключаем
    # и на сохранённом стеке: иначе повторная установка ждёт ACME, режет
    # проверку HTTPS до 3 попыток и падает «Установка неполная» при живом
    # сертификате. Правим только свой site-блок, чужой Caddyfile не трогаем.
    if [ "$HAS_CERT" = true ]; then
        if [ -f "$SELFSTEAL_DIR/Caddyfile" ] \
            && grep -qF "https://{\$SELF_STEAL_DOMAIN} {" "$SELFSTEAL_DIR/Caddyfile"; then
            if ! grep -qF 'tls /etc/caddy/ssl/fullchain.crt' "$SELFSTEAL_DIR/Caddyfile"; then
                # shellcheck disable=SC2016  # здесь нужны литеральные {$SELF_STEAL_DOMAIN}
                sed -i 's|^https://{\$SELF_STEAL_DOMAIN} {|https://{$SELF_STEAL_DOMAIN} {\n\ttls /etc/caddy/ssl/fullchain.crt /etc/caddy/ssl/private.key|' \
                    "$SELFSTEAL_DIR/Caddyfile" || true
            fi
            if grep -qF 'tls /etc/caddy/ssl/fullchain.crt' "$SELFSTEAL_DIR/Caddyfile"; then
                ok "найден готовый сертификат в $SELFSTEAL_DIR/ssl — ACME для домена не используется"
            else
                HAS_CERT=false
                warn "сертификат в $SELFSTEAL_DIR/ssl есть, но tls в Caddyfile подключить не удалось — считаю, что он не используется"
            fi
        else
            HAS_CERT=false
            warn "сертификат в ssl/ есть, но Caddyfile не наш (нет site-блока https://{\$SELF_STEAL_DOMAIN}) — чужой конфиг не правлю, ACME не отключаю"
        fi
    fi

    # --- DNS-проверка (не блокирующая) ------------------------------------
    # Сверяем A-запись с адресами, реально назначенными на этом сервере, а не с
    # «внешним IP» из ifconfig.io: при NAT/дополнительных адресах автоопределение
    # показывает адрес выхода, и раньше это давало ложное «сертификат не
    # выпустится» на полностью рабочем домене.
    if [ "$HAS_CERT" = true ]; then
        note "DNS не проверяю: для $DOMAIN используется готовый сертификат"
    elif command -v dig >/dev/null 2>&1 || command -v getent >/dev/null 2>&1; then
        self_a_ips="$( { dig +short A "$DOMAIN" 2>/dev/null || true
                         getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1}' || true; } \
                     | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | sort -u | tr '\n' ' ' | sed 's/ *$//' || true)"
        self_srv_ips="$(ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 \
                        | grep -v '^127\.' || true)"
        for _x in "${BIND_IP:-}" "${IP1:-}"; do
            [ -n "$_x" ] || continue
            printf '%s\n' "$self_srv_ips" | grep -qx "$_x" || self_srv_ips="$self_srv_ips"$'\n'"$_x"
        done
        self_srv_ips="$(printf '%s\n' "$self_srv_ips" | sort -u | tr '\n' ' ' | sed 's/ *$//')"
        self_a_match=""
        # shellcheck disable=SC2086  # разбор списка адресов по словам
        for _x in $self_a_ips; do
            case " $self_srv_ips " in
                *" $_x "*) self_a_match="$_x"; break ;;
            esac
        done
        if [ -z "$self_a_ips" ]; then
            warn "DNS: A-запись для $DOMAIN не найдена — Let's Encrypt не выпустится, пока домен не настроен."
        elif [ -n "$self_a_match" ]; then
            ok "DNS: $DOMAIN → $self_a_match"
        else
            note "DNS: $DOMAIN → $self_a_ips; адреса этого сервера: $self_srv_ips"
            note "если домен уже открывается и отдаёт заглушку — всё в порядке (кэш DNS/TTL)"
            note "ACME сработает, когда A-запись указывает на этот сервер: HTTP-01 проверяет её в момент выпуска"
        fi
        unset _x self_a_ips self_srv_ips self_a_match 2>/dev/null || true
    fi

    if [ "$HAS_CERT" = false ] && command -v dig >/dev/null; then
        _aaaa="$(dig +short +time=2 +tries=1 AAAA "$DOMAIN" | grep ':' || true)"
        if [ -n "$_aaaa" ]; then
            warn "Обнаружена запись AAAA. Проверьте доступность TCP/80 через IPv6 для выпуска сертификата."
        fi
    fi
    note "Запускаю Caddy…"
    start_caddy || die "Caddy: конфиг невалиден, запуск не удался или порт $SELFSTEAL_PORT не слушает. Проверьте docker logs selfsteal; существующие конфиги сохранены."

    cat > /etc/systemd/system/selfsteal.service <<EOF
[Unit]
Description=Caddy selfsteal (Remnawave decoy site)
After=network-online.target docker.service
Wants=network-online.target docker.service
ConditionPathExists=$SELFSTEAL_DIR/docker-compose.yml

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=$SELFSTEAL_DIR
ExecStart=$DOCKER_BIN compose up -d
ExecReload=$DOCKER_BIN compose up -d
ExecStop=$DOCKER_BIN compose down
TimeoutStartSec=180
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable selfsteal.service >/dev/null 2>&1 || die "Не удалось включить автозапуск Caddy"
    ok "Selfsteal запущен, автозагрузка включена (selfsteal.service)"

else
    hdr "9. Caddy selfsteal"
    note "Пропущено по выбору пользователя"
fi
if [ "$USE_SELFSTEAL" = yes ] || [ "$CERT_SOURCE" = external ]; then
    # --- сертификат для Hysteria2 -----------------------------------------
    # Hysteria2 работает внутри Xray ноды и требует файлы сертификата.
    # Копируем их из selfsteal (из ./ssl или из тома Caddy) в /opt/remnanode/cert
    # (он смонтирован в контейнер как /etc/remnanode/cert) и обновляем по таймеру:
    # Caddy продлевает сертификат сам, нода должна увидеть новый файл.
    cat > /usr/local/sbin/rw-cert-sync.sh <<'CERT_SYNC_EOF'
#!/bin/bash
# Синхронизация сертификата selfsteal → /opt/remnanode/cert (для Hysteria2).
# Источники: ./ssl (сертификат выпущен вручную/acme.sh) или том Caddy.
set -euo pipefail
umask 077
if [ "${RW_LOCK_HELD:-0}" != 1 ]; then exec 9>/run/lock/remnanode-ops.lock; fi
flock -n 9 || { echo "Другая операция с нодой уже выполняется" >&2; exit 1; }

ANSWERS=/etc/remnawave-setup/answers.env
DEST=/opt/remnanode/cert
DOMAIN=""; HYSTERIA=""
NO_RESTART=false
[ "${1:-}" = "--no-restart" ] && NO_RESTART=true
# shellcheck disable=SC1090
[ -f "$ANSWERS" ] && . "$ANSWERS"

if [ -z "${DOMAIN:-}" ]; then
    echo "домен selfsteal не задан — синхронизация сертификата не нужна"
    exit 0
fi

mkdir -p "$DEST" 2>/dev/null || true
chmod 700 "$DEST" 2>/dev/null || true
tmpd="$(mktemp -d)"
trap 'rm -rf "$tmpd"' EXIT

src_crt=""; src_key=""
if [ "${CERT_SOURCE:-}" = external ]; then
    src_crt="$CERT_DIR/fullchain.crt"
    src_key="$CERT_DIR/private.key"
elif [ -s /opt/selfsteal/ssl/fullchain.crt ] && [ -s /opt/selfsteal/ssl/private.key ]; then
    src_crt=/opt/selfsteal/ssl/fullchain.crt
    src_key=/opt/selfsteal/ssl/private.key
elif docker inspect -f '{{.State.Running}}' selfsteal 2>/dev/null | grep -q true; then
    # Caddy хранит ACME-сертификаты в своём томе: .../certificates/<issuer>/<домен>/
    p="$(docker exec selfsteal sh -c "find /data/caddy/certificates -type f -name '*.crt' -path '*/${DOMAIN}/*' 2>/dev/null | head -n 1" 2>/dev/null | tr -d '\r')"
    if [ -n "${p:-}" ]; then
        docker exec selfsteal cat "$p" > "$tmpd/fullchain.crt" 2>/dev/null || true
        docker exec selfsteal cat "${p%.crt}.key" > "$tmpd/private.key" 2>/dev/null || true
        if [ -s "$tmpd/fullchain.crt" ] && [ -s "$tmpd/private.key" ]; then
            src_crt="$tmpd/fullchain.crt"
            src_key="$tmpd/private.key"
        fi
    fi
fi

if [ -z "$src_crt" ]; then
    echo "сертификат для $DOMAIN не найден (selfsteal ещё не выпустил?) — повторим позже"
    exit 1
fi

# Verify the staged pair and hostname before touching the previous pair.
install -m 600 "$src_crt" "$tmpd/cert.pem"
install -m 600 "$src_key" "$tmpd/key.pem"
openssl x509 -in "$tmpd/cert.pem" -checkend 0 -noout >/dev/null
openssl verify -purpose sslserver -verify_hostname "$DOMAIN" -untrusted "$tmpd/cert.pem" "$tmpd/cert.pem" >/dev/null
openssl x509 -in "$tmpd/cert.pem" -pubkey -noout > "$tmpd/a"
openssl pkey -in "$tmpd/key.pem" -passin pass: -pubout > "$tmpd/b"
cmp -s "$tmpd/a" "$tmpd/b" || { echo "Ключ не соответствует сертификату" >&2; exit 1; }
if cmp -s "$tmpd/cert.pem" "$DEST/fullchain.crt" && cmp -s "$tmpd/key.pem" "$DEST/private.key"; then
    echo "Сертификат в $DEST уже актуален"
    exit 0
fi
for name in fullchain.crt private.key; do
    if [ -f "$DEST/$name" ]; then cp -p "$DEST/$name" "$tmpd/old-$name"; fi
done
restore_pair() {
    local f
    for f in fullchain.crt private.key; do
        if [ -s "$tmpd/old-$f" ]; then install -m 600 "$tmpd/old-$f" "$DEST/$f"; else rm -f "$DEST/$f"; fi
    done
}
install -m 600 "$tmpd/cert.pem" "$DEST/.new.crt"
install -m 600 "$tmpd/key.pem" "$DEST/.new.key"
mv -fT "$DEST/.new.crt" "$DEST/fullchain.crt"
mv -fT "$DEST/.new.key" "$DEST/private.key" || { restore_pair; exit 1; }
if [ "$NO_RESTART" = false ] && [ "${HYSTERIA:-no}" = yes ] && [ "$(docker inspect -f '{{.State.Running}}' remnanode 2>/dev/null || true)" = true ]; then
    if ! docker restart remnanode >/dev/null; then
        restore_pair
        docker start remnanode >/dev/null || true
        echo "Не удалось перезапустить ноду, прежний сертификат возвращён" >&2
        exit 1
    fi
fi
echo "Сертификат обновлён и проверен для $DOMAIN"
CERT_SYNC_EOF
    chmod 0755 /usr/local/sbin/rw-cert-sync.sh

    cat > /etc/systemd/system/rw-cert-sync.service <<'EOF'
[Unit]
Description=Sync selfsteal certificate to Remnawave Node (Hysteria2)
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rw-cert-sync.sh
EOF

    cat > /etc/systemd/system/rw-cert-sync.timer <<'EOF'
[Unit]
Description=Daily certificate sync for Hysteria2

[Timer]
OnCalendar=*-*-* 05:20:00
RandomizedDelaySec=20m
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now rw-cert-sync.timer >/dev/null 2>&1 \
        || die "Таймер синхронизации сертификата не включился"
    # Caddy выпускает сертификат уже после старта, поэтому ждём до 60 с:
    # без файлов в /opt/remnanode/cert Hysteria2 не поднимется.
    _cert_ok=false
    _cert_try=0
    while [ "$_cert_try" -lt 12 ]; do
        if /usr/local/sbin/rw-cert-sync.sh --no-restart >/dev/null 2>&1; then
            _cert_ok=true
            break
        fi
        if [ "$CERT_SOURCE" = external ]; then break; fi
        sleep 5
        _cert_try=$((_cert_try + 1))
    done
    unset _cert_try 2>/dev/null || true
    if [ "$_cert_ok" = true ]; then
        ok "Сертификат скопирован в $NODE_DIR/cert (для Hysteria2), обновление по таймеру"
    else
        if [ "$HYSTERIA" = yes ]; then die "Не удалось проверить и скопировать сертификат Hysteria2. Проверьте домен, цепочку и пару ключей."; fi
        warn "Сертификат для будущего включения HY2 пока недоступен."
    fi
    unset _cert_ok
fi

# ============================================================================
# 10. DNS-фильтрация (AdGuard DoT)
# ============================================================================
hdr "10. DNS"
if [ "$USE_DNS" = "yes" ]; then
    if [ -f /etc/systemd/resolved.conf.d/99-adguard-dot.conf ]; then
        dns_probe || die "Существующий DNS не отвечает; конфиги не изменены"
        note "Существующий DNS сохранён; изменение режима — через nodego dns"
        if [ ! -f "$STATE_DIR/dns-backup/complete" ]; then
            warn "Старая установка DNS без исходного снимка: автоматический dns off невозможен; нужен ручной бэкап."
        fi
    elif ! systemctl cat systemd-resolved.service >/dev/null 2>&1; then
        warn "systemd-resolved отсутствует: рабочий DNS не меняю, AdGuard не включён."
        USE_DNS=no
        set_answer USE_DNS no
    else
        dns_change on || die "DNS не включён; проверяйте сообщения отката и снимок $STATE_DIR/dns-backup"
    fi
else
    note "Пропущено: текущий системный DNS не меняется (отключение AdGuard: nodego dns off)"
fi

# ============================================================================
# 11. Автообновление
# ============================================================================
hdr "11. Ручное обновление и расписание"

    cat > /etc/systemd/system/rw-node-update.service <<'EOF'
[Unit]
Description=Remnawave Node auto-update
After=network-online.target docker.service
Wants=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rw-node-update.sh
TimeoutStartSec=900
EOF

    cat > /etc/systemd/system/rw-node-update.timer <<'EOF'
[Unit]
Description=Daily Remnawave Node update check

[Timer]
OnCalendar=*-*-* 04:30:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
if [ "$AUTO_UPDATE" = "yes" ]; then
    systemctl enable --now rw-node-update.timer >/dev/null 2>&1 || die "Таймер автообновления не включился"
    ok "Нода обновляется автоматически (~04:30, лог /var/log/remnawave-update.log)"
else
    if systemctl cat rw-node-update.timer >/dev/null 2>&1; then
        systemctl disable --now rw-node-update.timer >/dev/null 2>&1 \
            || die "Не удалось остановить прежний таймер автообновления"
    fi
    note "Автообновление ноды выключено"
fi

# Политикой обновлений ОС управляет администратор VPS.

# ============================================================================
# 12. Обслуживание: логи и очистка
# ============================================================================
hdr "12. Обслуживание"

# ============================================================ healthcheck ===
umask 077
cat > "$STATE_DIR/alerts.env" <<EOF
# Настройки алертов (меняются через nodego)
ALERTS=$(env_quote "$ALERTS")
TG_TOKEN=$(env_quote "$TG_TOKEN")
TG_CHAT=$(env_quote "$TG_CHAT")
EOF
chmod 600 "$STATE_DIR/alerts.env"
umask 022


cat > /etc/systemd/system/rw-healthcheck.service <<'EOF'
[Unit]
Description=Remnawave node healthcheck
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rw-healthcheck.sh
EOF

cat > /etc/systemd/system/rw-healthcheck.timer <<'EOF'
[Unit]
Description=Run Remnawave healthcheck every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF

# ================================================================ бэкапы ===

cat > /etc/systemd/system/rw-backup.service <<'EOF'
[Unit]
Description=Backup Remnawave configs
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rw-backup.sh create
EOF

cat > /etc/systemd/system/rw-backup.timer <<'EOF'
[Unit]
Description=Daily Remnawave config backup

[Timer]
OnCalendar=*-*-* 03:45:00
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now rw-healthcheck.timer >/dev/null 2>&1 || warn "healthcheck-таймер не включился"
systemctl enable --now rw-backup.timer >/dev/null 2>&1 || warn "бэкап-таймер не включился"
ok "healthcheck раз в 5 минут, бэкап конфигов ежедневно (хранится 14 копий)"



mkdir -p /var/log/remnanode
cat > /etc/logrotate.d/remnanode <<'EOF'
/var/log/remnanode/*.log {
    size 50M
    rotate 5
    compress
    missingok
    notifempty
    copytruncate
}
EOF

chmod 644 /etc/logrotate.d/remnanode
ok "Ротация логов ноды настроена"

# ============================================================================
# 13. Готовые конфиги для панели
# ============================================================================
hdr "13. Готовые конфиги для панели"
/usr/local/sbin/rw-configs.sh generate --test "${FROM_ARGS[@]}" || die "Профиль не опубликован. Проверьте сообщения генератора."
/usr/local/sbin/rw-configs.sh brief
PROFILE_PATH="$(/usr/local/sbin/rw-configs.sh path selected)"
[ -s "$PROFILE_PATH" ] || die "Файл выбранного профиля не найден."
ok "Обязательные входы и сертификаты приняты Xray"
# ============================================================================
# 14. Проверка
# ============================================================================
hdr "14. Проверка"
sleep 3

say "  ${C_BLD}Контейнеры:${C_OFF}"
docker ps --format '    {{.Names}}  {{.Status}}  {{.Image}}' 2>/dev/null || warn "docker ps недоступен"

say ""
say "  ${C_BLD}Слушающие порты:${C_OFF}"
for p in "$NODE_PORT" "$CONNECT_PORT" 80 "$SELFSTEAL_PORT"; do
    [ -n "$p" ] || continue
    if ss -tlnH "sport = :$p" 2>/dev/null | grep -q .; then
        say "    :$p/tcp — слушается"
    else
        note "    :$p/tcp — свободен"
    fi
done
if [ "$HYSTERIA" = "yes" ]; then
    if ss -ulnH "sport = :$CONNECT_PORT" 2>/dev/null | grep -q .; then
        say "    :$CONNECT_PORT/udp — слушается (Hysteria2)"
    else
        note "    :$CONNECT_PORT/udp — свободен: слушается, когда hysteria-инбаунд появится в профиле панели"
    fi
fi

say ""
say "  ${C_BLD}Ядро ноды:${C_OFF} $(docker exec remnanode sh -c 'xray version 2>/dev/null || /usr/local/bin/xray version 2>/dev/null' 2>/dev/null | head -n1 || echo n/a)"

if [ "$USE_SELFSTEAL" = "yes" ]; then
    say ""
    say "  ${C_BLD}Проверка selfsteal:${C_OFF}"
    CERT_OK=false
    _tries=12
    [ "$HAS_CERT" = true ] && _tries=3
    probe_addr=127.0.0.1
    if [ "$PROFILE" = hy2 ] && [ "$DUAL_IP" = yes ]; then probe_addr=$IP1; fi
    for _i in $(seq 1 "$_tries"); do
        if curl -fsS --max-time 5 --resolve "$DOMAIN:$SELFSTEAL_PORT:$probe_addr" \
                "https://$DOMAIN:$SELFSTEAL_PORT/" -o /dev/null 2>/dev/null; then
            CERT_OK=true
            break
        fi
        sleep 5
    done
    unset _i _tries 2>/dev/null || true

    if [ "$CERT_OK" = true ]; then
        ok "HTTPS работает, сертификат доверенный"
    else
        warn "HTTPS не поднялся — сертификат не выпущен или не подхвачен"
        note "частые причины:"
        note "  • порт 80 закрыт снаружи (cloud firewall / security group)"
        note "  • A-запись домена указывает не на этот сервер"
        note "  • ACME-API недоступен у хостера (проверьте вывод «Проверка сети») "
        note "  • домен за прокси, и валидация не доходит до сервера"
        note "лог Caddy:"
        docker exec selfsteal sh -c 'tail -n 5 /var/log/caddy/access.log 2>/dev/null' 2>/dev/null \
            | sed 's/^/      /' || true
        note "дальше: docker logs --tail 40 selfsteal"
    fi
fi

say ""
say "  ${C_BLD}systemd:${C_OFF}"
for u in remnanode selfsteal rw-secondary-ip; do
    if systemctl cat "$u.service" >/dev/null 2>&1; then
        say "    $u.service: $(systemctl is-enabled "$u.service" 2>/dev/null || echo -), $(systemctl is-active "$u.service" 2>/dev/null || echo -)"
    fi
done

if systemctl cat rw-node-update.timer >/dev/null 2>&1; then
    say "    rw-node-update.timer: $(systemctl is-enabled rw-node-update.timer 2>/dev/null || echo -), след. запуск: $(systemctl show -p NextElapseUSecRealtime --value rw-node-update.timer 2>/dev/null | cut -c1-19)"
fi
for _t in rw-healthcheck rw-backup; do
    if systemctl cat "$_t.timer" >/dev/null 2>&1; then
        say "    $_t.timer: $(systemctl is-active "$_t.timer" 2>/dev/null || echo -)"
    fi
done
unset _t 2>/dev/null || true

if [ "$DUAL_IP" = "yes" ]; then
    say ""
    say "  ${C_BLD}Второй IP:${C_OFF}"
    ip -4 addr show dev "${IFACE:-$(ip -o route show default | awk '{print $5; exit}')}" 2>/dev/null | grep -E 'inet ' | sed 's/^/    /' || true
    say "    правило SNAT: $(iptables -t nat -S POSTROUTING 2>/dev/null | grep -c "to-source $IP2") шт."
fi

if [ "$USE_DNS" = "yes" ]; then
    say ""
    say "  ${C_BLD}DNS:${C_OFF} $(resolvectl status 2>/dev/null | grep -m1 'DNS Servers' | sed 's/^ *//' || echo n/a)"
fi

# ============================================================================
# 15. Что дальше
# ============================================================================
wait_service remnanode "$NODE_PORT" || die "Итоговая проверка: нода/API недоступны"
if [ "$USE_SELFSTEAL" = yes ]; then
    wait_service selfsteal "$SELFSTEAL_PORT" || die "Итоговая проверка: Caddy недоступен"
    [ "$CERT_OK" = true ] || die "Установка неполная: доверенный HTTPS selfsteal пока не работает"
fi
/usr/local/sbin/rw-backup.sh create >/dev/null || die "Первая полная копия не создана"
/usr/local/sbin/rw-healthcheck.sh --report || warn "Проверьте nodego doctor"
sha256sum "$NODE_DIR/.env" > "$OPS_DIR/managed.new"
chmod 600 "$OPS_DIR/managed.new"
mv -fT "$OPS_DIR/managed.new" "$STATE_DIR/managed.sha256"
if [ -f "${BASH_SOURCE[0]}" ]; then
    install_receipt > "$OPS_DIR/last-apply.new"
    chmod 600 "$OPS_DIR/last-apply.new"
    mv -fT "$OPS_DIR/last-apply.new" "$STATE_DIR/last-apply.sha256"
fi
archive_old_cron
rm -f -- "$STATE_DIR/first-run.incomplete"
INSTALL_OK=true
hdr "Нода и профиль подготовлены локально"
say "  1. В Remnawave откройте Config Profiles и создайте отдельный профиль для теста."
say "     JSON содержит входы и правила самой ноды. Путь — $PROFILE_PATH"
say "     nodego configs selected выводит JSON с приватным ключом. Не публикуйте его."
say "  2. В Nodes → Management назначьте профиль этой ноде. API $NODE_PORT, адрес панели $PANEL_IP."
say "  3. В Squads разрешите нужные входы. Привяжите их в Hosts и проверьте видимость."
say "  4. После подключения панели выполните nodego doctor --full --strict."
say "     Обновите тестовую подписку, подключитесь и откройте HTTPS-сайт для каждого протокола."
say "  Панель и клиент пока не проверены. Изменения подписки из установщика не отправлялись."
say "  FakeDNS — отдельная опция клиентского шаблона. Инструкция доступна через nodego fakedns."
say "  Диагностика — nodego doctor. Показать копии — nodego backup list."
