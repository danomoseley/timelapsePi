#!/bin/bash
# Copy the photo archive on the backup server to a second drive, so one failed disk or a mistaken
# delete doesn't lose it. Meant for the server that backupArchive.sh copies to (run nightly from
# cron there), and by hand for an external drive:
#
#   mirrorArchive.sh                      copy MIRROR_SOURCE to MIRROR_DEST
#   mirrorArchive.sh /media/usb/Camp      copy MIRROR_SOURCE there instead
#
# config.cfg settings:
#   MIRROR_SOURCE    directory to copy, e.g. /media/Big6/Camp
#   MIRROR_DEST      where the copy goes, e.g. /media/Big3/Camp-backup
#   MIRROR_EXCLUDE   optional space-separated rsync --exclude patterns (files the user can't read)
#   NTFY_URL         ntfy topic for a notification when a run fails; unset = syslog only
#
# Nothing is ever deleted from the copy (no --delete), so files deleted or lost from the source stay
# there. The copy must be on a different drive from the source and not on the root filesystem, so an
# unmounted drive is reported instead of filled in on the system disk. SQLite databases copied while
# something writes to them can come out damaged, so each .db file copied is checked and copied again
# once if needed (a database already damaged in the source is only logged).

MIRROR_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")"; pwd -P)
source "$MIRROR_DIR/config.cfg"

source_dir=${MIRROR_SOURCE%/}
dest_dir=${1:-$MIRROR_DEST}
dest_dir=${dest_dir%/}
state_file="$MIRROR_DIR/mirror_state"

log () { logger -t mirrorArchive "$*"; echo "$*"; }
send_alert () {
    [ -n "$NTFY_URL" ] || return 0
    curl -sS --fail --max-time 30 -H "Title: $1" -H "Priority: $3" -H "Tags: floppy_disk" \
        -d "$2" "$NTFY_URL" > /dev/null
}
fail () {
    log "Mirror of $source_dir to $dest_dir failed: $1"
    send_alert "Photo archive copy failed" "$(hostname): copying $source_dir to $dest_dir failed: $1" high
    echo "failed" > "$state_file"
    exit 1
}

exec 9> /tmp/timelapsePi-mirror.lock
flock -n 9 || { echo "Another mirrorArchive.sh is running"; exit 0; }

[ -n "$source_dir" ] && [ -n "$dest_dir" ] || fail "MIRROR_SOURCE and MIRROR_DEST must be set in config.cfg"
[ -d "$source_dir" ] && [ -n "$(ls -A "$source_dir")" ] || fail "$source_dir is missing or empty (drive not mounted?)"

dest_parent=$(dirname "$dest_dir")
[ -d "$dest_parent" ] || fail "$dest_parent does not exist (drive not mounted?)"
dest_mount=$(findmnt -n -o TARGET -T "$dest_parent")
source_mount=$(findmnt -n -o TARGET -T "$source_dir")
[ "$dest_mount" != "/" ] || fail "$dest_parent is on the root filesystem (drive not mounted?)"
[ "$dest_mount" != "$source_mount" ] || fail "$dest_dir is on the same drive as $source_dir"
mkdir -p "$dest_dir" || fail "cannot create $dest_dir"

excludes=()
for pattern in $MIRROR_EXCLUDE; do
    excludes+=(--exclude="$pattern")
done

copy () {
    # -rlt: owners/groups/permissions of the source users can't be kept without root anyway
    nice -n 19 ionice -c3 rsync -rlt "${excludes[@]}" --out-format='%n' "$@" 2> "$error_file"
}

started=$(date +%s)
error_file=$(mktemp)
copied_list=$(mktemp)
trap 'rm -f "$error_file" "$copied_list"' EXIT

copy "$source_dir/" "$dest_dir/" > "$copied_list"
status=$?
[ $status -eq 0 ] || fail "rsync exit $status: $(tail -3 "$error_file" | tr '\n' ' ' | cut -c1-300)"

copied=$(grep -vc '/$' "$copied_list")
damaged=""
db_check () { sqlite3 -readonly "$1" 'PRAGMA quick_check;' 2>&1 | head -1; }
while IFS= read -r path; do
    [[ "$path" == *.db ]] || continue
    result=$(db_check "$dest_dir/$path")
    [ "$result" = "ok" ] && continue
    if [ "$(db_check "$source_dir/$path")" != "ok" ]; then
        log "$path is already damaged in $source_dir (${result:0:100}), copied as is"
        continue
    fi
    log "$path copy failed its check (${result:0:100}), copying it again"
    sleep 60
    copy --ignore-times "$source_dir/$path" "$dest_dir/$path" > /dev/null
    result=$(db_check "$dest_dir/$path")
    [ "$result" = "ok" ] || damaged="$damaged $path"
done < "$copied_list"
[ -z "$damaged" ] || fail "database copies failed their check:$damaged"

log "Mirrored $source_dir to $dest_dir: $copied files copied in $(( $(date +%s) - started ))s"
if [ "$(cat "$state_file" 2>/dev/null)" = "failed" ]; then
    send_alert "Photo archive copy working again" "$(hostname): copying $source_dir to $dest_dir works again." default
fi
echo "ok $(date +%s)" > "$state_file"
