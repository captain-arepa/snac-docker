#!/bin/sh
set -eu
umask 007

user=
source=
type=
destination=
lock=
log=
copied=no
cleanup='not needed'
result=failed
following=0
muted=0
members=0
bookmarks=0
existing=0
errors=0
restored=0
restore_status='not needed'
filenames='following_accounts.csv blocked_accounts.csv lists.csv bookmarks.csv'
started=$(date +%s)

finish() {
    status=$?
    trap - EXIT HUP INT TERM
    if [ "$copied" = yes ]; then
        if rm -f "$destination"; then
            cleanup=removed
        else
            cleanup=failed
            status=1
            result=failed
        fi
    fi
    if [ -n "$lock" ]; then
        for name in $filenames; do
            backup="$lock/$name"
            if [ -e "$backup" ] || [ -L "$backup" ]; then
                original="$import_dir/$name"
                if [ -e "$original" ] || [ -L "$original" ] ||
                    ! mv -nT "$backup" "$original" ||
                    [ -e "$backup" ] || [ -L "$backup" ]; then
                    printf 'Error: Cannot restore %s; original preserved at %s. Resolve the conflict before removing the lock.\n' \
                        "$original" "$backup" >&2
                    restore_status=failed
                    status=1
                    result=failed
                else
                    restored=$((restored + 1))
                    if [ "$restore_status" != failed ]; then
                        restore_status=restored
                    fi
                fi
            fi
        done
        if [ "$restore_status" != failed ]; then
            if ! rmdir "$lock"; then
                status=1
                result=failed
            fi
        fi
    fi
    if [ -n "$log" ]; then
        if [ "$status" -ne 0 ] && [ -s "$log" ]; then
            cat "$log" >&2
        fi
        if ! rm -f "$log"; then
            status=1
            result=failed
        fi
    fi
    elapsed=$(( $(date +%s) - started ))
    printf '\nCSV import report\n'
    printf 'User: %s | Type: %s | Result: %s\n' "${user:-not selected}" "${type:-not selected}" "$result"
    printf 'Source: %s (preserved)\n' "${source:-not selected}"
    printf 'Following: %s | MUTEd: %s | List members added: %s | Bookmarked: %s\n' \
        "$following" "$muted" "$members" "$bookmarks"
    printf 'Already present: %s | Reported item errors: %s\n' "$existing" "$errors"
    printf 'Container copy: %s | Elapsed: %ss\n' "$cleanup" "$elapsed"
    printf 'Existing CSVs: %s | Restored: %s\n' "$restore_status" "$restored"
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
user_dir="/data/snac/user/$user"
[ -f "$user_dir/user.json" ] || fail "User $user does not exist."

printf 'CSV path under /imports (e.g. following.csv or user/lists.csv): '
IFS= read -r source || fail 'No CSV path supplied.'
case "$source" in
    /imports/*) ;;
    /*|'') fail 'Select a CSV under /imports.' ;;
    *) source="/imports/$source" ;;
esac
source=$(realpath "$source") || fail 'Cannot resolve the selected CSV path.'
case "$source" in
    /imports/*.csv) ;;
    *) fail 'Select a .csv file that resolves inside /imports.' ;;
esac
[ -f "$source" ] && [ -r "$source" ] || fail 'The selected CSV is not a readable regular file.'

printf 'Import type:\n  1) Following\n  2) Blocked accounts (imported as MUTEs)\n  3) Lists\n  4) Bookmarks\nChoice [1-4]: '
IFS= read -r choice || fail 'No import type supplied.'
case "$choice" in
    1|following) type=following; filename=following_accounts.csv ;;
    2|blocked) type=blocked; filename=blocked_accounts.csv ;;
    3|lists) type=lists; filename=lists.csv ;;
    4|bookmarks) type=bookmarks; filename=bookmarks.csv ;;
    *) fail 'Choose 1, 2, 3 or 4.' ;;
esac

lock_path="$user_dir/.csv-import.lock"
mkdir "$lock_path" || fail 'Cannot acquire the user import lock; another import may be running.'
lock=$lock_path
import_dir="$user_dir/import"
mkdir -p "$import_dir"
# Reject directories before moving any files.
for name in $filenames; do
    if [ -e "$import_dir/$name" ] && [ ! -f "$import_dir/$name" ] &&
        [ ! -L "$import_dir/$name" ]; then
        fail "$import_dir/$name is not a regular file or symlink."
    fi
done
# import_csv reads all four filenames, not just the selected one.
for name in $filenames; do
    if [ -e "$import_dir/$name" ] || [ -L "$import_dir/$name" ]; then
        mv "$import_dir/$name" "$lock/$name"
    fi
done

destination="$import_dir/$filename"
log=$(mktemp /tmp/snac-import.XXXXXX)
copied=yes
cp "$source" "$destination"
printf 'Importing %s for %s; remote lookups may take some time...\n' "$type" "$user"
command_status=0
snac import_csv /data/snac "$user" > "$log" 2>&1 || command_status=$?

# Missing unselected files are expected; snac returns 0 even for item failures.
stats=$(awk -v dir="$import_dir/" -v selected="$destination" '
    { gsub(/~\/import\//, dir) }
    index($0, "Importing from " selected "...") { opened = 1 }
    index($0, "Following ") { following++ }
    index($0, "MUTEd actor ") { muted++ }
    index($0, "Added ") && index($0, " to list ") { members++ }
    index($0, "Bookmarked ") { bookmarks++ }
    /already followed|already MUTEd/ { existing++ }
    /Webfinger error|Cannot follow|Error getting object/ { errors++ }
    index($0, "Cannot open file ") {
        expected = 0
        n = split("following_accounts.csv blocked_accounts.csv lists.csv bookmarks.csv", names, " ")
        for (i = 1; i <= n; i++)
            if (dir names[i] != selected && index($0, "Cannot open file " dir names[i]))
                expected = 1
        if (!expected) errors++
    }
    END {
        printf "%d %d %d %d %d %d %d\n",
            following, muted, members, bookmarks, existing, errors, opened
    }
' "$log")
read -r following muted members bookmarks existing errors opened <<EOF
$stats
EOF

[ "$command_status" -eq 0 ] || fail "snac exited with status $command_status."
[ "$opened" -eq 1 ] || fail 'snac did not report opening the selected CSV.'
if [ "$errors" -gt 0 ]; then
    result='completed with errors'
    exit 1
fi
result=completed
exit 0
