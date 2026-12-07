#!/bin/bash
set -e
umask 002

dir=$(cd $(dirname $0); pwd -P)
source $dir/config.cfg
source $dir/pullAlert.sh

libx264_preset=${LIBX264_PRESET:-medium}
# Lower CRF = higher quality, 17 should be effectively lossless and 23 is default
libx264_crf=${LIBX264_CRF:-17}

# How the 60x step picks frames from each run's new segments:
#   select (default) - keep exactly every 60th frame. Each run's chunk then joins the day's video
#       with no repeated or dropped frames, so no trimming is needed.
#   setpts - the original method: squeeze time with setpts=PTS/60 and let ffmpeg's frame-rate
#       conversion drop frames. That conversion lets ~2 extra frames through at the start of every
#       run, a visible stall at each join; trimming SNIP_MICROSECONDS (found by trial, ~2.24 frames
#       at 25 fps) hides most of it. Kept as a fallback: FRAME_SELECTION=setpts in config.cfg.
FRAME_SELECTION=${FRAME_SELECTION:-select}
snip_microseconds=${SNIP_MICROSECONDS:-89600}
if [ "$FRAME_SELECTION" = "setpts" ]; then
    speedup_args=(-filter:v "setpts=PTS/60" -ss "${snip_microseconds}us")
else
    speedup_args=(-filter:v "select='not(mod(n,60))',setpts=N/(25*TB)" -fps_mode passthrough)
fi

# The camera Pi (user@address) to pull recordings from
PI_HOST=${PI_HOST:-pi@192.168.2.14}

CURL_UPLOAD_LIMIT=${CURL_UPLOAD_LIMIT:-500k}
DAILY_TIMELAPSE_UPLOAD_INTERVAL=${DAILY_TIMELAPSE_UPLOAD_INTERVAL:-30}

start=$SECONDS

date=$(date '+%y%m%d')
log_file="$dir/$date-output.txt"

start_minute=$(date '+%M')

tmp_dir="$dir/$date"
if [ ! -d $tmp_dir ]; then
    mkdir $tmp_dir
fi

processing_dir="$tmp_dir/output"
if [ -d $processing_dir ]; then
    echo "$processing_dir exists, already in progress? Exiting." | tee -a $log_file
    exit
fi

mkdir $processing_dir

trap "rm -Rf ${processing_dir}" EXIT

get_video_duration () {
    file_path=$1
    if [ -f "$file_path" ]; then
        video_duration=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 -sexagesimal "$file_path")
        echo $video_duration
    else
        echo "File not found ${file_path}" | tee -a $log_file
    fi
}

append_new_video () {
    speed=$1
    if [ -f "${dir}/${date}-${speed}.mp4" ]; then
        tik=$SECONDS
        echo "file '${dir}/${date}-${speed}.mp4'" >> "${processing_dir}/${date}-${speed}-list.txt"
        echo "file '${processing_dir}/${date}-${speed}.mp4'" >> "${processing_dir}/${date}-${speed}-list.txt"
        nice -19 ffmpeg -loglevel error -y -r 25 -f concat -safe 0 -i "${processing_dir}/${date}-${speed}-list.txt" -c copy -f mp4 "${processing_dir}/${date}-${speed}.mp4~incomplete" | tee -a $log_file
        mv "${processing_dir}/${date}-${speed}.mp4~incomplete" "${processing_dir}/${date}-${speed}.mp4"
        merge_timestamp=$(get_video_duration "${dir}/${date}-${speed}.mp4")
        echo "${speed}x merge timestamp: ${merge_timestamp}" | tee -a $log_file
        echo "${speed}x concat: $((SECONDS-tik))s" | tee -a $log_file
    else
        echo "No ${speed}x video yet, no concat to do." | tee -a $log_file
    fi
}

print_stats () {
    tik=$1
    display_name=$2
    elapsed_seconds=$((SECONDS-tik))
    elapsed_time=$(date -d@${elapsed_seconds} -u +%H:%M:%S)
    echo "${display_name}: ${elapsed_time} (${elapsed_seconds}s)" | tee -a $log_file
}

# Cloudflare Stream + KV. The site shows whatever video ids the KV keys hold, so a new video only
# replaces the old one once it is uploaded and ready to stream, and old videos are deleted only
# after KV has moved on. (Dec 2 2026: a failed encode uploaded nothing, yet the old code had
# already deleted the previous video, wrote "null" to KV and rotated the empty id into place, so
# the next run deleted the clip the site was still showing.)
#
# config.cfg settings:
#   STREAM_READY_WAIT_SECONDS   how long to wait for Stream to finish encoding an upload before
#                               giving up on it and keeping the current video (default 180)
#   UPLOAD_ALERT_AFTER_FAILURES ntfy alert (NTFY_URL, see pullAlert.sh) after this many runs in a
#                               row with a failed upload (default 2)
stream_ready_wait_seconds=${STREAM_READY_WAIT_SECONDS:-180}
upload_alert_after_failures=${UPLOAD_ALERT_AFTER_FAILURES:-2}
upload_state_file="$dir/upload_alert_state"

stream_api="https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID}/stream"

valid_video_id () { [[ "$1" =~ ^[0-9a-f]{32}$ ]]; }

# prints the new video's id, or nothing when the upload failed
upload_stream_video () {
    filepath=$1
    response=$(curl -sS --limit-rate ${CURL_UPLOAD_LIMIT} -X POST --header "Authorization: Bearer ${CLOUDFLARE_AUTH_TOKEN}" -F "file=@$filepath" "$stream_api" 2>> "$log_file") || true
    video_id=$(jq -r '.result.uid // empty' <<<"$response" 2>/dev/null) || true
    if ! valid_video_id "$video_id"; then
        echo "Upload of $filepath failed: ${response:0:500}" >> "$log_file"
        video_id=""
    fi
    echo $video_id
}

# returns 0 once the video is ready to stream, 1 if it isn't within STREAM_READY_WAIT_SECONDS
wait_for_video_ready_to_stream () {
    video_id=$1
    waited=0
    while true; do
        response=$(curl -sS --max-time 30 -X GET --header "Authorization: Bearer ${CLOUDFLARE_AUTH_TOKEN}" --url "$stream_api/${video_id}" --header 'Content-Type: application/json' 2>> "$log_file") || true
        ready_to_stream=$(jq -r '.result.readyToStream' <<<"$response" 2>/dev/null) || true
        state=$(jq -r '.result.status.state // empty' <<<"$response" 2>/dev/null) || true

        if [ "${ready_to_stream}" = "true" ]; then
            echo "Video ${video_id} ready to stream" | tee -a $log_file
            return 0
        fi
        if [ "$state" = "error" ] || (( waited >= stream_ready_wait_seconds )); then
            echo "Giving up on video ${video_id} (state: ${state:-unknown}): ${response}" | tee -a $log_file
            return 1
        fi
        echo "Waiting 10s for video (${video_id}) to be ready to stream..." | tee -a $log_file
        sleep 10
        waited=$((waited+10))
    done
}

generate_stream_video_downloads () {
    video_id=$1
    response=$(curl -sS --limit-rate ${CURL_UPLOAD_LIMIT} -X POST --header "Authorization: Bearer ${CLOUDFLARE_AUTH_TOKEN}" "$stream_api/$video_id/downloads" 2>> "$log_file") || true
    url=$(jq -r '.result.default.url // empty' <<<"$response" 2>/dev/null) || true
    echo $url
}

delete_stream_video () {
    video_id=$1
    if ! valid_video_id "$video_id"; then
        return 0
    fi
    echo "Deleting Cloudflare Stream video (id: ${video_id})" | tee -a $log_file
    status_code=$(curl -s --max-time 60 --write-out '%{http_code}' --output /dev/null --request DELETE --url "$stream_api/${video_id}" --header 'Content-Type: application/json' --header "Authorization: Bearer ${CLOUDFLARE_AUTH_TOKEN}") || true
    echo "Status: ${status_code}" | tee -a $log_file
}

# returns 1 when Cloudflare didn't confirm the write
put_kv_value () {
    key=$1
    value=$2
    response=$(curl -sS --max-time 60 --request PUT --url https://api.cloudflare.com/client/v4/accounts/${CLOUDFLARE_ACCOUNT_ID}/storage/kv/namespaces/${CLOUDFLARE_KV_NAMESPACE_ID}/values/${TIMELAPSE_IDENTIFIER}-${key} --header 'Content-Type: multipart/form-data' --header "Authorization: Bearer ${CLOUDFLARE_AUTH_TOKEN}" --form metadata={} --form-string "value=$value" 2>> "$log_file") || true

    success=$(jq -r '.success' <<<"$response" 2>/dev/null) || true

    echo "KV setting ${TIMELAPSE_IDENTIFIER}-${key}=${value}" | tee -a $log_file
    echo "KV success: ${success}" | tee -a $log_file
    [ "$success" = "true" ]
}

# publish_stream_video FILE KIND VIDEO_KV_KEY URL_KV_KEY: upload FILE, point the KV keys at it, and
# rotate the ids kept in latest_KIND_video_id.txt / previous_KIND_video_id.txt. The video the site
# showed until now becomes "previous" and is deleted by the next publish of the same KIND, so
# viewers who loaded it just before the switch can finish watching. On any failure the site keeps
# its current video, the new upload is deleted, and this returns 1. Sets published_video_id.
publish_stream_video () {
    local file=$1 kind=$2 video_key=$3 url_key=$4
    local latest_file="${dir}/latest_${kind}_video_id.txt" previous_file="${dir}/previous_${kind}_video_id.txt"
    local new_id url old_id
    published_video_id=""

    if [ ! -s "$file" ]; then
        echo "Not uploading the ${kind}: $file is missing or empty" | tee -a $log_file
        return 1
    fi
    new_id=$(upload_stream_video "$file")
    echo "Latest ${kind} video id ${new_id:-(upload failed, see above)}" | tee -a $log_file
    if [ -z "$new_id" ]; then
        return 1
    fi
    if ! wait_for_video_ready_to_stream "$new_id" || ! put_kv_value "$video_key" "$new_id"; then
        echo "Keeping the current ${kind} on the site" | tee -a $log_file
        delete_stream_video "$new_id"
        return 1
    fi

    url=$(generate_stream_video_downloads "$new_id")
    if [[ "$url" == https://* ]]; then
        put_kv_value "$url_key" "$url" || true
    else
        echo "No download URL for ${new_id}, leaving ${url_key} as it was" | tee -a $log_file
    fi

    if [ -f "$previous_file" ]; then
        delete_stream_video "$(cat "$previous_file")"
        rm "$previous_file"
    fi
    if [ -f "$latest_file" ]; then
        old_id=$(cat "$latest_file")
        if valid_video_id "$old_id"; then
            echo "$old_id" > "$previous_file"
        fi
    fi
    echo "$new_id" > "$latest_file"
    published_video_id=$new_id
}

# upload_check FAILED_WHAT: record this run's uploads (FAILED_WHAT empty = all fine) and alert via
# ntfy after upload_alert_after_failures failed runs in a row, once, then once more on recovery.
upload_check () {
    local failed=$1 failures=0 alerted=0
    if [ -f "$upload_state_file" ]; then
        read -r failures alerted < "$upload_state_file" || true
    fi
    if [ -z "$failed" ]; then
        if [ "${alerted:-0}" = "1" ]; then
            send_alert "Timelapse uploads working again" "Cloudflare Stream uploads from make.sh are working again." default || return 0
        fi
        echo "0 0" > "$upload_state_file"
        return 0
    fi
    failures=$(( ${failures:-0} + 1 ))
    if [ "${alerted:-0}" != "1" ] && (( failures >= upload_alert_after_failures )); then
        if send_alert "Timelapse upload failing" "make.sh couldn't publish the ${failed} to Cloudflare Stream (${failures} runs in a row); the site keeps showing the previous video. See ${log_file}." high; then
            alerted=1
        fi
    fi
    echo "$failures ${alerted:-0}" > "$upload_state_file"
}

echo "$(date '+%y%m%d%H%M%S')" | tee -a $log_file

tik=$SECONDS
echo "Starting rsync..." | tee -a $log_file
# Time out instead of hanging when the Pi is unreachable (Nov 24 2026: a run hung for hours when
# its WiFi stalled mid-transfer, and one from Nov 19 was still waiting on a dead address 13 days
# later), and keep rsync's errors in the log.
count_recordings () { shopt -s nullglob; local f=("$tmp_dir"/*.h264); shopt -u nullglob; echo ${#f[@]}; }
before_count=$(count_recordings)
rsync_status=0
nice -19 rsync --remove-source-files -a --timeout=120 \
    -e "ssh -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=15 -o ServerAliveCountMax=4" \
    --include="${date}*.h264" --exclude='*' "${PI_HOST}:~/timelapsePi/vid/" $tmp_dir >> $log_file 2>&1 || rsync_status=$?
if [ $rsync_status -ne 0 ]; then
    echo "Rsync from ${PI_HOST} failed (exit ${rsync_status}), see above" | tee -a $log_file
    pull_check 0 "rsync from ${PI_HOST} failed (exit ${rsync_status})" || true
    exit 1
fi
pull_check $(( $(count_recordings) - before_count )) "" || true
print_stats $tik "Rsync"

shopt -s nullglob
for f in $tmp_dir/*.h264; do echo "file '$f'" >> "$processing_dir/${date}-list.txt"; done
shopt -u nullglob

if [ ! -s "$processing_dir/${date}-list.txt" ]; then
    echo "Nothing to do, exiting." | tee -a $log_file
    rm -Rf $tmp_dir
    exit
fi

tik=$SECONDS
echo "Starting FFmpeg 60x processing (preset: ${libx264_preset}, crf: ${libx264_crf}, frames: ${FRAME_SELECTION})..." | tee -a $log_file
# Decoding every camera frame was ~60% of this step's CPU, so the GPU decodes them (output is
# frame-for-frame identical). The 1-in-60 frames kept are still encoded with libx264, so the day's
# video stays one consistent encode. If the GPU decode fails (e.g. the NVIDIA driver broke after a
# kernel update), the step runs again on the CPU.
encode_60x () {
    nice -19 ffmpeg -loglevel error -y "$@" -r 25 -f concat -safe 0 -i $processing_dir/${date}-list.txt "${speedup_args[@]}" -c:v libx264 -preset "$libx264_preset" -crf "$libx264_crf" -an -f mp4 "${processing_dir}/${date}-60.mp4"
}
if ! encode_60x -hwaccel cuda >> $log_file 2>&1; then
    echo "GPU decode failed (see above), encoding on the CPU instead" | tee -a $log_file
    encode_60x | tee -a $log_file
fi
print_stats $tik "FFmpeg 60x"

append_new_video "60"

nice -19 ffmpeg -loglevel error -y -r 25 -sseof -10 -i "${processing_dir}/${date}-60.mp4" -c copy "${processing_dir}/latest-clip-60.mp4" | tee -a $log_file

tik=$SECONDS
ffmpeg -loglevel error -y -hwaccel cuda -i "${processing_dir}/latest-clip-60.mp4" -an -c:v h264_nvenc -preset p7 -tune hq -rc constqp -f mp4 "${processing_dir}/latest-clip-60-web.mp4" | tee -a $log_file
print_stats $tik "FFmpeg latest-clip-60-web"

echo "Starting upload to Cloudflare Stream..." | tee -a $log_file

failed_uploads=""

if [ "$1" != "sunset" ]; then
    tik=$SECONDS

    echo "Uploading latest clip..." | tee -a $log_file
    publish_stream_video "${processing_dir}/latest-clip-60-web.mp4" clip "latest-clip-video-id" "latest-clip-download-url" \
        || failed_uploads="latest clip"

    print_stats $tik "Latest clip upload"
else
    echo "Skipping latest clip upload" | tee -a $log_file
fi

if [ $(( 10#$start_minute % $DAILY_TIMELAPSE_UPLOAD_INTERVAL )) -eq 0 ] || [ "$1" == "sunset" ]; then
    tik=$SECONDS
    echo "Starting FFmpeg 480x processing..." | tee -a $log_file
    #/home/dan/nvidia/ffmpeg/ffmpeg -loglevel error -y -hwaccel cuda -i "${processing_dir}/${date}-60.mp4" -filter:v "setpts=PTS/16" -an -c:v h264_nvenc -preset p7 -tune hq -rc constqp -f mp4 "${processing_dir}/${date}-960.mp4" | tee -a $log_file
    ffmpeg -loglevel error -y -hwaccel cuda -i "${processing_dir}/${date}-60.mp4" -filter:v "setpts=PTS/8" -an -c:v h264_nvenc -preset p7 -tune hq -rc constqp -f mp4 "${processing_dir}/${date}-480.mp4" | tee -a $log_file
    #nice -19 ffmpeg -loglevel error -y -i "${processing_dir}/${date}-60.mp4" -filter:v "setpts=PTS/16" -c:v libx264 -preset "$libx264_preset" -crf "$libx264_crf" -an -f mp4 "${processing_dir}/${date}-960.mp4" | tee -a $log_file
    print_stats $tik "FFmpeg 480x"
fi

mv $processing_dir/*.mp4 $dir

trap - EXIT

rm -Rf $tmp_dir

ln -sf "${dir}/${date}-60.mp4" "${dir}/latest-60.mp4"
ln -sf "${dir}/${date}-480.mp4" "${dir}/latest-480.mp4"
ln -sf "$log_file" "${dir}/latest-output.txt"

if [ $(( 10#$start_minute % $DAILY_TIMELAPSE_UPLOAD_INTERVAL )) -eq 0 ] || [ "$1" == "sunset" ]; then
    tik=$SECONDS

    echo "Uploading latest daily timelapse..." | tee -a $log_file
    if publish_stream_video "${dir}/${date}-480.mp4" timelapse "latest-video-id" "latest-download-url"; then
        if [ "$1" == "sunset" ]; then
            echo "Swapping clip for full timelapse for end of day" | tee -a $log_file
            put_kv_value "latest-clip-video-id" "$published_video_id" || failed_uploads="${failed_uploads:+$failed_uploads and the }end-of-day clip swap"
        fi
    else
        failed_uploads="${failed_uploads:+$failed_uploads and the }daily timelapse"
    fi

    print_stats $tik "Latest timelapse upload"
else
    echo "Skipping latest timelapse processing and upload" | tee -a $log_file
fi

upload_check "$failed_uploads"

print_stats $start "Total processing"

