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
