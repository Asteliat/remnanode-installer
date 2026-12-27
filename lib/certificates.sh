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
