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
