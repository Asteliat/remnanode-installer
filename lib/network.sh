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
