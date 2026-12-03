#!/bin/bash
# Copy archive/ (the photos takePic.sh saves) to the backup server(s), then delete local photo days
# that are old enough and safely copied, so the Pi's disk doesn't fill up. takePic.sh sources this
# every PIC_SYNC_INTERVAL minutes; it can also be run by hand.
#
# config.cfg settings:
#   REMOTE_SERVER_HOST/_PATH, REMOTE_BACKUP_SERVER_HOST/_PATH   rsync destinations (user@host, dir)
#   RSYNC_BWLIMIT                 rsync --bwlimit in KB/s
#   LOCAL_PHOTO_KEEP_DAYS         keep this many days of photos on the Pi (default 30)
#   LOCAL_PHOTO_MAX_DISK_PERCENT  above this disk use, delete the oldest backed-up days sooner,
#                                 keeping at least today (default 85)
#   NTFY_URL                      ntfy topic URL for an alert when no backup has worked for
#                                 BACKUP_ALERT_AFTER_HOURS (default 24); unset = syslog only
#
# Photos are only deleted right after an rsync to every configured destination succeeded, and only
# from days before today, so every deleted file is known to be on the server(s). Without any
# destination nothing is deleted. (Jan 2025-Dec 2026 the backup failed silently: media.home was
# reinstalled and the Pi rejected its new host key.)

BACKUP_DIR=$(cd $(dirname ${BASH_SOURCE[0]}); pwd -P)
source $BACKUP_DIR/config.cfg

set +e

(
    # One run at a time: after an outage the first sync can take hours
    flock -n 9 || exit 0

    log () { logger -t backupArchive "$*"; }
    state_file="$BACKUP_DIR/backup_state"
    photo_dir="$BACKUP_DIR/archive/photo"
    keep_days=${LOCAL_PHOTO_KEEP_DAYS:-30}
    max_disk_percent=${LOCAL_PHOTO_MAX_DISK_PERCENT:-85}
    alert_after_hours=${BACKUP_ALERT_AFTER_HOURS:-24}

    send_alert () {
        [ -n "$NTFY_URL" ] || return 0
        curl -sS --fail --max-time 30 -H "Title: $1" -H "Priority: $3" -H "Tags: camera" \
            -d "$2" "$NTFY_URL" > /dev/null
    }

    destinations=0
    failed=""
    for dest in "$REMOTE_SERVER_HOST:$REMOTE_SERVER_PATH" "$REMOTE_BACKUP_SERVER_HOST:$REMOTE_BACKUP_SERVER_PATH"; do
        [ "$dest" = ":" ] && continue
        destinations=$((destinations+1))
        error=$(nice -n 19 rsync -a --timeout=300 --bwlimit=$RSYNC_BWLIMIT "$BACKUP_DIR/archive/" "$dest/archive" 2>&1 >/dev/null)
        status=$?
        if [ $status -ne 0 ]; then
            failed="$failed ${dest%%:*}"
            log "rsync to $dest failed ($status): ${error:0:300}"
        fi
    done
    [ $destinations -gt 0 ] || exit 0

    now=$(date +%s)
    last_ok=$now
    alerted=0
    [ -f "$state_file" ] && read -r last_ok alerted < "$state_file"

    if [ -n "$failed" ]; then
        if [ "$alerted" != "1" ] && (( now - last_ok >= alert_after_hours * 3600 )); then
            if send_alert "Photo backup failing" "$(hostname): no photo backup to${failed} since $(date -d "@$last_ok" '+%b %-d %H:%M'). Old photos are kept on the Pi until it works again." high; then
                alerted=1
            fi
        fi
        echo "$last_ok $alerted" > "$state_file"
        exit 1
    fi
    if [ "$alerted" = "1" ]; then
        send_alert "Photo backup working again" "$(hostname): photo backups are working again." default
    fi
    echo "$now 0" > "$state_file"

    # Everything up to now is on the server(s). Day folders are named YYMMDD.
    [ -n "$BACKUP_DIR" ] && [ -d "$photo_dir" ] || exit 0
    today=$(date +%y%m%d)
    cutoff=$(date -d "-$keep_days days" +%y%m%d)
    days=$(ls "$photo_dir" | grep -E '^[0-9]{6}$' | sort)
    disk_percent () { df --output=pcent "$photo_dir" | tail -1 | tr -dc '0-9'; }
    for day in $days; do
        [ "$day" \< "$today" ] || break
        if [ "$day" \< "$cutoff" ]; then
            reason="older than $keep_days days"
        elif [ "$(disk_percent)" -ge "$max_disk_percent" ]; then
            reason="disk at $(disk_percent)%"
        else
            break
        fi
        rm -r -- "$photo_dir/$day" && log "Deleted local photos for $day ($reason, backed up)"
    done
) 9> /tmp/timelapsePi-backup.lock
