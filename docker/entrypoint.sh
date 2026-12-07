#!/bin/sh
set -eu
umask 007

# This source's upgrade command returns 1 on success and 0 on failure.
if [ "${1:-}" = upgrade ]; then
    if snac "$@"; then
        echo "Error: snac upgrade failed; inspect the diagnostics above." >&2
        exit 1
    else
        status=$?
        if [ "$status" -eq 1 ]; then
            exit 0
        fi
        exit "$status"
    fi
fi

# Maintenance commands must not initialize or rewrite a stopped instance.
if [ "${1:-}" != httpd ]; then
    exec snac "$@"
fi
if [ "$#" -ne 2 ] || [ "$2" != /data/snac ]; then
    echo "Error: this image serves only /data/snac." >&2
    exit 1
fi

: "${SNAC_BASE_URL:?Set SNAC_BASE_URL to the public HTTPS URL}"
: "${SNAC_PORT:=8001}"
url_config=$(jq -cen --arg url "$SNAC_BASE_URL" '
    $url | capture("^https://(?<host>[A-Za-z0-9.-]+)(?<prefix>(/[^?#[:space:]]*)?)$")
    | .prefix |= rtrimstr("/")
') || {
    echo "Error: SNAC_BASE_URL must be https://hostname with an optional path prefix (no query or fragment)." >&2
    exit 1
}
port=$(jq -cen --arg port "$SNAC_PORT" '
    $port | select(test("^[0-9]+$")) | tonumber | select(. >= 1024 and . <= 65535)
') || {
    echo "Error: SNAC_PORT must be an integer between 1024 and 65535." >&2
    exit 1
}
host=$(printf '%s' "$url_config" | jq -r .host)
prefix=$(printf '%s' "$url_config" | jq -r .prefix)

if [ ! -f /data/snac/server.json ]; then
    if [ -e /data/snac ]; then
        echo "Error: /data/snac exists without server.json; inspect the incomplete initialization before retrying." >&2
        exit 1
    fi
    printf '0.0.0.0\n%s\n%s\n%s\n\n' "$port" "$host" "$prefix" | snac init /data/snac
    cp /usr/local/share/snac/po/*.po /data/snac/lang/
fi

if ! jq -e --arg host "$host" --arg prefix "$prefix" '
    .host == $host and .prefix == $prefix and (.protocol // "https") == "https"
' /data/snac/server.json >/dev/null; then
    echo "Error: SNAC_BASE_URL differs from the stored instance identity; restore the original URL." >&2
    exit 1
fi

# Preserve admin settings and layout; only the Docker listener is managed here.
config_tmp=$(mktemp /data/snac/.server.json.XXXXXX)
trap 'rm -f "$config_tmp"' EXIT HUP INT TERM
jq --argjson port "$port" '
    .address = "0.0.0.0" | .port = $port | .fastcgi = false
' /data/snac/server.json > "$config_tmp"
chmod 660 "$config_tmp"
mv "$config_tmp" /data/snac/server.json
trap - EXIT HUP INT TERM
exec snac "$@"
