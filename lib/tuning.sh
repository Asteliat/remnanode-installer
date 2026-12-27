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
