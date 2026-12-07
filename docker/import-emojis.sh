#!/bin/sh
set -eu
umask 007

user=
lock=
destination=
committed=no
result=failed
imported=0
skipped=0
ignored=0
started=$(date +%s)

finish() {
    status=$?
    trap - EXIT HUP INT TERM
    if [ -n "$lock" ]; then
        for image in "$lock/images/"*; do
            [ -f "$image" ] || continue
            live="$destination/${image##*/}"
            if [ "$committed" = no ] && [ "$image" -ef "$live" ]; then
                if ! rm -f "$live"; then
                    status=1
                    result=failed
                fi
            fi
            if ! rm -f "$image"; then
                status=1
                result=failed
            fi
        done
        if ! rm -f "$lock/original.json" "$lock/emojis.json" "$lock/next.json" ||
            ! rmdir "$lock/images" "$lock"; then
            status=1
            result=failed
        fi
    fi
    if [ "$committed" = no ]; then
        imported=0
    fi
    printf '\nEmoji import report\n'
    printf 'User: %s | Result: %s\n' "${user:-not selected}" "$result"
    printf 'Imported and registered: %s | Conflicts skipped: %s | Unsupported entries: %s\n' \
        "$imported" "$skipped" "$ignored"
    printf 'Source: /emojis (preserved) | Elapsed: %ss\n' "$(( $(date +%s) - started ))"
    if [ "$imported" -gt 0 ]; then
        printf 'Live images retained in %s; no snac restart required.\n' "$destination"
    fi
    exit "$status"
}
trap finish EXIT
trap 'result=interrupted; exit 130' INT
trap 'result=interrupted; exit 143' TERM
trap 'result=interrupted; exit 129' HUP

fail() {
    printf 'Error: %s\n' "$1" >&2
    exit 1
}

printf 'Destination snac username: '
IFS= read -r user || fail 'No username supplied.'
case "$user" in
    ''|*[!A-Za-z0-9_]*) fail 'Usernames may contain only letters, numbers and underscores.' ;;
esac
[ -f "/data/snac/user/$user/user.json" ] || fail "User $user does not exist."
[ -d /emojis ] || fail '/emojis is not mounted.'
registry=/data/snac/emojis.json
[ -f "$registry" ] && [ ! -L "$registry" ] || fail 'Expected a regular /data/snac/emojis.json from an initialized instance.'
base_url=$(jq -er '
    select((.protocol // "https") == "https")
    | select(.host | test("^[A-Za-z0-9.-]+$"))
    | select((.prefix // "") | test("^(/[^?#[:space:]]*)?$"))
    | "https://" + .host + ((.prefix // "") | rtrimstr("/"))
' /data/snac/server.json) || fail 'Cannot determine the public HTTPS URL from server.json.'

lock_path=/data/snac/.emoji-import.lock
mkdir "$lock_path" || fail 'Cannot acquire emoji import lock; another import may be running.'
lock=$lock_path
mkdir "$lock/images"
cp "$registry" "$lock/original.json"
jq -e 'select(type == "object")' "$lock/original.json" > "$lock/emojis.json" ||
    fail 'emojis.json must contain a valid JSON object.'
destination="/data/snac/user/$user/static/emoji"
mkdir -p "$destination"

for source in /emojis/* /emojis/.[!.]* /emojis/..?*; do
    [ -e "$source" ] || [ -L "$source" ] || continue
    name=${source##*/}
    extension=$(printf '%s' "${name##*.}" | tr '[:upper:]' '[:lower:]')
    case "$extension" in
        png|gif|jpg|jpeg|webp) ;;
        *) ignored=$((ignored + 1)); continue ;;
    esac
    stem=${name%.*}
    case "$stem" in
        ''|*[!A-Za-z0-9_]*)
            fail "Invalid shortcode in $name; use only letters, numbers and underscores before the extension."
            ;;
    esac
    resolved=$(realpath "$source") || fail "Cannot resolve $source."
    case "$resolved" in
        /emojis/*) ;;
        *) fail "$source resolves outside /emojis." ;;
    esac
    [ -f "$resolved" ] && [ -r "$resolved" ] || fail "$source is not a readable regular image file."
    filename="$stem.$extension"
    shortcode=":$stem:"
    conflict=$(jq -r --arg key "$shortcode" '
        has($key) or any(.[]; if type == "object" then has($key) else false end)
    ' "$lock/emojis.json")
    if [ "$conflict" = true ] || [ -e "$destination/$filename" ] ||
        [ -L "$destination/$filename" ]; then
        printf 'Skipping %s: shortcode or destination already exists.\n' "$name"
        skipped=$((skipped + 1))
        continue
    fi
    cp "$resolved" "$lock/images/$filename"
    jq --arg key "$shortcode" --arg url "$base_url/$user/s/emoji/$filename" \
        '. + {($key): $url}' "$lock/emojis.json" > "$lock/next.json"
    mv "$lock/next.json" "$lock/emojis.json"
    # Hard linking publishes without overwriting and allows rollback by inode.
    ln "$lock/images/$filename" "$destination/$filename"
    imported=$((imported + 1))
done

if [ "$imported" -gt 0 ]; then
    cmp -s "$registry" "$lock/original.json" ||
        fail 'emojis.json changed during the import; retry after the other edit finishes.'
    chmod "$(stat -c %a "$registry")" "$lock/emojis.json"
    # Keep the atomic mapping publication and rollback state inseparable.
    trap '' HUP INT TERM
    mv -T "$lock/emojis.json" "$registry"
    committed=yes
    trap 'result=interrupted; exit 130' INT
    trap 'result=interrupted; exit 143' TERM
    trap 'result=interrupted; exit 129' HUP
fi
result=completed
exit 0
