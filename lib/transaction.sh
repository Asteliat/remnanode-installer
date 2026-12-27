begin_snapshot() {
    local item
    umask 077
    OPS_DIR="$(mktemp -d /etc/.remnanode-txn.XXXXXXXX)"
    mkdir -p "$NODE_DIR" "$OPS_DIR/old"
    for item in answers.env alerts.env net.env net.owned configs tuning.conf; do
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
        for f in answers.env alerts.env tuning.conf; do
            if [ -f "$OPS_DIR/old/$f" ]; then cp -a "$OPS_DIR/old/$f" "$STATE_DIR/"; fi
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
