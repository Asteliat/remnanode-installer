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
