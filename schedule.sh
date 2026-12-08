#!/bin/bash

DIR=$(cd $(dirname $0); pwd -P)
source $DIR/config.cfg

# photo (default): takePic.sh every minute from sunrise to sunset. Run this either from cron at
#     midnight, or once by hand to set up a #SCHEDULE_COMMAND line that reruns it at sunset.
# video: start the timelapsePi service (takeVid.py) at sunrise and stop it at sunset; root's
#     crontab runs this script at midnight (see crontab_root_example.txt).
TIMELAPSE_MODE=${TIMELAPSE_MODE:-photo}

command="$DIR/takePic.sh"
schedule_command="$DIR/schedule.sh"
start_command="/sbin/service timelapsePi start \&\& systemctl enable timelapsePi"
stop_command="/sbin/service timelapsePi stop \&\& systemctl disable timelapsePi"

# Run at midnight by cron: today's times. Run at sunset by the #SCHEDULE_COMMAND line: tomorrow's.
if [ "$(date +%-H)" -lt 12 ]; then
    schedule_date=$(date +"%Y-%m-%d")
else
    schedule_date=$(date --date='tomorrow' +"%Y-%m-%d")
fi

# Sunrise and sunset from sun.py (no network needed). The camera (schedule.sh), the timelapse runs
# (scheduleTimelapse.sh) and wildlifeDigest.py all use it, so they agree. Until Dec 2026 this asked
# api.sunrise-sunset.org, which failed for a week from Nov 25 2026 (no network). A failure keeps the
# current schedule.
fail () {
    echo "$1, keeping the current schedule" >&2
    logger -t "$(basename "$0")" "$1, keeping the current schedule"
    exit 1
}

read -r sunrise sunset < <(python3 "$DIR/sun.py" "$SUNRISE_SUNSET_LATITUDE" "$SUNRISE_SUNSET_LONGITUDE" "$schedule_date" 2>&1)
time_re='^[0-9]{2}:[0-9]{2}$'
[[ "$sunrise" =~ $time_re && "$sunset" =~ $time_re ]] || fail "sun.py failed: $sunrise $sunset"

echo "Sunrise: $sunrise"
echo "Sunset: $sunset"

IFS=':' read sunrise_hour sunrise_minute <<< "$sunrise"
sunrise_hour=$((10#$sunrise_hour))
sunrise_minute=$((10#$sunrise_minute))
sunrise_minute=$((sunrise_minute-SUNRISE_SUNSET_BUFFER_MINUTES))
if ((sunrise_minute < 0)); then
    sunrise_minute=$((60+sunrise_minute))
    sunrise_hour=$((sunrise_hour-1))	
fi

cron_hour_start=$((sunrise_hour+1))

IFS=':' read sunset_hour sunset_minute <<< "$sunset"
sunset_hour=$((10#$sunset_hour))
sunset_minute=$((10#$sunset_minute))
sunset_minute=$((sunset_minute+SUNRISE_SUNSET_BUFFER_MINUTES))
if ((sunset_minute > 59)); then
    sunset_minute=$((sunset_minute-60))
    sunset_hour=$((sunset_hour+1))
fi


cron_hour_end=$((sunset_hour-1))

cron=$(crontab -l)
if [ "$TIMELAPSE_MODE" = "video" ]; then
    sunrise_cron="$sunrise_minute $sunrise_hour * * * $start_command #START_COMMAND"
    sunset_cron="$sunset_minute $sunset_hour * * * $stop_command #STOP_COMMAND"

    cron=$(sed "s,.*#START_COMMAND$,$sunrise_cron,g" <<< "$cron")
    cron=$(sed "s,.*#STOP_COMMAND$,$sunset_cron,g" <<< "$cron")
    tags="START_COMMAND STOP_COMMAND"
else
    sunrise_cron="$sunrise_minute-59 $sunrise_hour * * * $command $sunrise_minute #SUNRISE_COMMAND"
    range_cron="* $cron_hour_start-$cron_hour_end * * * $command #RANGE_COMMAND"
    sunset_cron="0-$sunset_minute $sunset_hour * * * $command $sunset_minute #SUNSET_COMMAND"
    schedule_cron="$sunset_minute $sunset_hour * * * $schedule_command #SCHEDULE_COMMAND"

    cron=$(sed "s,.*#SUNRISE_COMMAND$,$sunrise_cron,g" <<< "$cron")
    cron=$(sed "s,.*#RANGE_COMMAND$,$range_cron,g" <<< "$cron")
    cron=$(sed "s,.*#SUNSET_COMMAND$,$sunset_cron,g" <<< "$cron")
    cron=$(sed "s,.*#SCHEDULE_COMMAND$,$schedule_cron,g" <<< "$cron")
    tags="SUNRISE_COMMAND RANGE_COMMAND SUNSET_COMMAND"
    # The sunset rerun is optional: setups that run this from cron at midnight don't have it
    if grep -q '#SCHEDULE_COMMAND$' <<< "$cron"; then
        tags="$tags SCHEDULE_COMMAND"
    fi
fi

for tag in $tags; do
    if ! printf '%s\n' "$cron" | grep -qE "^[0-9*][0-9*/,-]* [0-9][0-9-]* \* \* \* .*#${tag}\$"; then
        fail "New crontab is missing a valid #${tag} line"
    fi
done

echo "$cron" | crontab -

if [ "$TIMELAPSE_MODE" != "video" ]; then
    timezone=$(date +%Z)
    expires_sunrise=$(date -d "$schedule_date $sunrise_hour:$sunrise_minute $timezone" --utc +'%Y-%m-%dT%H:%M:%SZ')

    /home/pi/.local/bin/aws s3 cp --quiet "$DIR/black.jpg" s3://camp.danomoseley.com/latest_pic.jpg --expires "$expires_sunrise"

    source $DIR/weather.sh
fi
