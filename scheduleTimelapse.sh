#!/bin/bash

DIR=$(cd $(dirname $0); pwd -P)
source $DIR/config.cfg

make_command="/usr/bin/screen -dmS make-timelapse ${DIR}/make.sh"

tomorrow=$(date --date='tomorrow' +"%Y-%m-%d")

url="http://api.sunrise-sunset.org/json?date=$tomorrow&lat=$SUNRISE_SUNSET_LATITUDE&lng=$SUNRISE_SUNSET_LONGITUDE"
# api.sunrise-sunset.org, retried; on Nov 25-Dec 1 2026 the lookup failed (no network) and the old
# code installed 7:00 as both sunrise and sunset (start 6:30, stop 19:30). Now a failed lookup keeps
# the current schedule.
fail () {
    echo "$1, keeping the current schedule" >&2
    logger -t "$(basename "$0")" "$1, keeping the current schedule"
    exit 1
}

time_re='^[0-9]{1,2}:[0-9]{2}:[0-9]{2} (AM|PM)$'
for attempt in 1 2 3 4 5; do
    result=$(curl -sS --max-time 30 "$url" 2>&1)
    sunrise=$(echo "$result" | jq -r '.results.sunrise // empty' 2>/dev/null)
    sunset=$(echo "$result" | jq -r '.results.sunset // empty' 2>/dev/null)
    if [[ "$sunrise" =~ $time_re && "$sunset" =~ $time_re ]]; then
        break
    fi
    sunrise=""
    [ "$attempt" -lt 5 ] && sleep 60
done
[ -n "$sunrise" ] || fail "Sunrise/sunset lookup failed: ${result:0:200}"

sunrise=$(date -d "$sunrise UTC" +%-I:%M)
sunset=$(date -d "$sunset UTC" +%-I:%M)

echo "Sunrise: ${sunrise}am"
echo "Sunset: ${sunset}pm"

IFS=':' read sunrise_hour sunrise_minute <<< "$sunrise"
sunrise_hour=$((10#$sunrise_hour))
sunrise_range_start_hour=$sunrise_hour
sunrise_minute=$((10#$sunrise_minute))
sunrise_range_start_minute=$((sunrise_minute-SUNRISE_SUNSET_BUFFER_MINUTES))
if ((sunrise_range_start_minute < 0)); then
    sunrise_range_start_minute=$((60+sunrise_range_start_minute))
    sunrise_range_start_hour=$((sunrise_range_start_hour-1))	
fi


IFS=':' read sunset_hour sunset_minute <<< "$sunset"
sunset_hour=$((sunset_hour+12))
sunset_range_end_hour=$sunset_hour
sunset_minute=$((10#$sunset_minute))
sunset_minute_with_buffer=$((sunset_minute+SUNRISE_SUNSET_BUFFER_MINUTES-10))
sunset_range_end_minute=$sunset_minute_with_buffer
sunset_range_end_minute=$(echo "($sunset_range_end_minute + 9) / 10 * 10" | bc)

if [ "$sunset_range_end_minute" -eq "$sunset_minute_with_buffer" ]; then
    sunset_range_end_minute=$((sunset_range_end_minute+10))
fi

if ((sunset_range_end_minute > 59)); then
    sunset_range_end_minute=$((sunset_range_end_minute-60))
    sunset_range_end_hour=$((sunset_range_end_hour+1))
fi

sunset_finale_minute=$((sunset_range_end_minute+10))
sunset_finale_hour=$sunset_range_end_hour
if ((sunset_finale_minute > 59)); then
    sunset_finale_minute=$((sunset_finale_minute-60))
    sunset_finale_hour=$((sunset_finale_hour+1))
fi

range_hour_start=$((sunrise_range_start_hour+1))
range_hour_end=$((sunset_range_end_hour-1))

sunrise_range_cron="$sunrise_range_start_minute-59/10 $sunrise_range_start_hour * * * $make_command #SUNRISE_RANGE_COMMAND"
sunset_range_cron="0-$sunset_range_end_minute/10 $sunset_range_end_hour * * * $make_command #SUNSET_RANGE_COMMAND"
sunset_finale_cron="$sunset_finale_minute $sunset_finale_hour * * * $make_command sunset #SUNSET_FINALE_COMMAND"
range_cron="*/10 $range_hour_start-$range_hour_end * * * $make_command #RANGE_COMMAND"

# Optional: wildlifeDigest.py (see setupWildlifeDigest.sh) runs WILDLIFE_DIGEST_DELAY_MINUTES after
# the sunset finale, once the day's photos are in. Only set if the crontab has a line ending in
# #WILDLIFE_DIGEST_COMMAND.
digest_total=$(( sunset_finale_hour * 60 + sunset_finale_minute + ${WILDLIFE_DIGEST_DELAY_MINUTES:-60} ))
((digest_total > 23 * 60 + 59)) && digest_total=$((23 * 60 + 59))
digest_cron="$((digest_total % 60)) $((digest_total / 60)) * * * ${DIR}/mdenv/bin/python ${DIR}/wildlifeDigest.py > /dev/null 2>\&1 #WILDLIFE_DIGEST_COMMAND"

cron=$(crontab -l)
cron=$(sed "s,.*#SUNRISE_RANGE_COMMAND$,$sunrise_range_cron,g" <<< "$cron")
cron=$(sed "s,.*#RANGE_COMMAND$,$range_cron,g" <<< "$cron")
cron=$(sed "s,.*#SUNSET_RANGE_COMMAND$,$sunset_range_cron,g" <<< "$cron")
cron=$(sed "s,.*#SUNSET_FINALE_COMMAND$,$sunset_finale_cron,g" <<< "$cron")
cron=$(sed "s,.*#WILDLIFE_DIGEST_COMMAND$,$digest_cron,g" <<< "$cron")

for tag in SUNRISE_RANGE_COMMAND RANGE_COMMAND SUNSET_RANGE_COMMAND SUNSET_FINALE_COMMAND; do
    if ! printf '%s\n' "$cron" | grep -qE "^[0-9*][0-9*/,-]* [0-9][0-9-]* \* \* \* .*#${tag}\$"; then
        fail "New crontab is missing a valid #${tag} line"
    fi
done

echo "$cron" | crontab -

