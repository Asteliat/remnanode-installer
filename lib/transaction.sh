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
