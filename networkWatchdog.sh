#!/bin/bash
# Network watchdog for the camera Pi. Run from root's crontab every minute:
#   * * * * * /home/pi/timelapsePi/networkWatchdog.sh
#
# The Pi's WiFi (brcmfmac) can stall under the video upload load without logging anything: on
# Nov 24 2026 it went silent mid-transfer and stayed down for a week, until a manual reboot, while
# recordings filled the disk. This checks that the router answers pings and:
#   - turns WiFi power saving off (a common cause of these stalls; it comes back on at boot),
#   - after RECONNECT_MINUTES without an answer, asks wpa_supplicant to reconnect,
#   - after REBOOT_MINUTES, reboots, at most once per MIN_REBOOT_INTERVAL_MINUTES so a router that
#     is simply off doesn't cause a reboot loop.
# Everything it does goes to syslog with the tag networkWatchdog (grep networkWatchdog /var/log/syslog).

RECONNECT_MINUTES=${RECONNECT_MINUTES:-5}
REBOOT_MINUTES=${REBOOT_MINUTES:-15}
MIN_REBOOT_INTERVAL_MINUTES=${MIN_REBOOT_INTERVAL_MINUTES:-60}
IFACE=${IFACE:-wlan0}

STATE=/run/networkWatchdog.down_since          # tmpfs: cleared by a reboot
LAST_REBOOT=/var/lib/networkWatchdog.last_reboot  # survives reboots

log () { logger -t networkWatchdog "$*"; }

exec 9>/run/networkWatchdog.lock
flock -n 9 || exit 0

if [ -e "/sys/class/net/$IFACE" ] && /sbin/iw dev "$IFACE" get power_save 2>/dev/null | grep -q ': on'; then
    /sbin/iw dev "$IFACE" set power_save off && log "turned $IFACE power saving off"
fi

gateway=$(ip route show default 2>/dev/null | awk '/default/ {print $3; exit}')
gateway=${GATEWAY:-${gateway:-192.168.2.1}}

if ping -c 3 -W 5 -q "$gateway" >/dev/null 2>&1; then
    if [ -f "$STATE" ]; then
        log "network back after $(( ($(date +%s) - $(cat "$STATE")) / 60 )) min"
        rm -f "$STATE" "$STATE.reconnected"
    fi
    exit 0
fi

now=$(date +%s)
if [ ! -f "$STATE" ]; then
    echo "$now" > "$STATE"
    log "no answer from $gateway"
    exit 0
fi
down_minutes=$(( (now - $(cat "$STATE")) / 60 ))

if [ "$down_minutes" -ge "$RECONNECT_MINUTES" ] && [ ! -f "$STATE.reconnected" ]; then
    touch "$STATE.reconnected"
    log "no answer from $gateway for $down_minutes min, reconnecting $IFACE"
    /sbin/wpa_cli -i "$IFACE" reconnect >/dev/null 2>&1
fi

if [ "$down_minutes" -ge "$REBOOT_MINUTES" ]; then
    last=$(cat "$LAST_REBOOT" 2>/dev/null || echo 0)
    if [ $(( now - last )) -lt $(( MIN_REBOOT_INTERVAL_MINUTES * 60 )) ]; then
        exit 0   # rebooted recently and it didn't help; wait
    fi
    log "no answer from $gateway for $down_minutes min, rebooting. Recent kernel messages:"
    dmesg | tail -15 | while read -r line; do log "  $line"; done
    echo "$now" > "$LAST_REBOOT"
    sync
    /sbin/reboot
fi
