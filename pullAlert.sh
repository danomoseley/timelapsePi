# Sourced by make.sh: send an ntfy notification when no new recordings have arrived from the
# camera Pi for a while (Nov 2026: its WiFi stalled and nothing was pulled for days before anyone
# noticed), and once more when they arrive again. Covers the Pi being unreachable, rsync failing
# and the camera simply not recording.
#
# config.cfg settings:
#   NTFY_URL              ntfy topic URL, e.g. https://ntfy.sh/your-topic (unset: alerts are only logged)
#   ALERT_AFTER_MINUTES   minutes with nothing new before alerting (default 30; recordings are
#                         split every few minutes and make.sh runs every 10)

alert_after_minutes=${ALERT_AFTER_MINUTES:-30}
pull_state_file=${PULL_STATE_FILE:-$dir/pull_alert_state}

# log a line to the run's log
alert_log () { echo "$*" | tee -a "$log_file"; }

# send_alert TITLE MESSAGE PRIORITY: returns non-zero when the notification couldn't be sent
send_alert () {
    local title=$1 message=$2 priority=$3
    if [ -z "${NTFY_URL:-}" ]; then
        alert_log "Alert (NTFY_URL not set): $title"
        return 0
    fi
    if curl -sS --fail --max-time 30 -H "Title: $title" -H "Priority: $priority" -H "Tags: camera" \
            -d "$message" "$NTFY_URL" > /dev/null 2>> "$log_file"; then
        alert_log "Alert sent: $title"
    else
        alert_log "Alert failed, will retry next run: $title"
        return 1
    fi
}

# pull_check NEW_COUNT PROBLEM: record this run's pull. NEW_COUNT is how many recordings arrived,
# PROBLEM describes why none did (e.g. the rsync error), or is empty.
pull_check () {
    local new_count=$1 problem=$2
    local now last_ok=0 alerted=0
    now=$(date +%s)
    if [ -f "$pull_state_file" ]; then
        read -r last_ok alerted < "$pull_state_file" || true
        [[ $last_ok =~ ^[0-9]+$ ]] || last_ok=0
        [[ $alerted =~ ^[01]$ ]] || alerted=0
    fi

    if [ "$new_count" -gt 0 ]; then
        if [ "$alerted" = 1 ]; then
            send_alert "Timelapse recordings arriving again" \
                "$new_count new recording(s) pulled from ${PI_HOST} at $(date '+%H:%M')." default && alerted=0
        fi
        last_ok=$now
    else
        # Count from the first run of the day, not from last night's final recording
        if [ "$(date -d "@$last_ok" +%F)" != "$(date -d "@$now" +%F)" ]; then
            last_ok=$now
        fi
        local minutes=$(( (now - last_ok) / 60 ))
        if [ "$alerted" = 0 ] && [ "$minutes" -ge "$alert_after_minutes" ]; then
            send_alert "Timelapse: no new recordings for ${minutes} minutes" \
                "Nothing new from ${PI_HOST} since $(date -d "@$last_ok" '+%H:%M'). Last run: ${problem:-the pull worked but there was nothing new (is takeVid.py recording?)}" \
                high && alerted=1
        fi
    fi
    echo "$last_ok $alerted" > "$pull_state_file"
}
