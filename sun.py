#!/usr/bin/env python3
"""Sunrise and sunset for a place and day, in this machine's local time. No network needed.

    sun.py LATITUDE LONGITUDE [YYYY-MM-DD]     prints "HH:MM HH:MM" (sunrise sunset, 24-hour)

schedule.sh (camera Pi), scheduleTimelapse.sh (backup server) and wildlifeDigest.py all use it, so
the camera, the timelapse runs and the digest agree on the times. It replaced api.sunrise-sunset.org,
whose lookup failed for a week in Nov 2026 (no network at camp). Same method as that service: NOAA's
solar calculator (Meeus), official sunrise/sunset (sun's centre 0.833 degrees below the horizon);
results agree with it to within a minute. Works with Python 3.7 (the camera Pi's).
"""
import calendar
import math
import sys
import time
from datetime import date, datetime


def _julian_day(d):
    y, m = d.year, d.month
    if m <= 2:
        y, m = y - 1, m + 12
    a = y // 100
    return math.floor(365.25 * (y + 4716)) + math.floor(30.6001 * (m + 1)) + d.day + 2 - a + a // 4 - 1524.5


def _sun(jd):
    """(declination in degrees, equation of time in minutes) at Julian day jd."""
    t = (jd - 2451545.0) / 36525.0
    l0 = (280.46646 + t * (36000.76983 + t * 0.0003032)) % 360
    m = 357.52911 + t * (35999.05029 - 0.0001537 * t)
    e = 0.016708634 - t * (0.000042037 + 0.0000001267 * t)
    mr = math.radians(m)
    c = (math.sin(mr) * (1.914602 - t * (0.004817 + 0.000014 * t)) +
         math.sin(2 * mr) * (0.019993 - 0.000101 * t) + math.sin(3 * mr) * 0.000289)
    omega = math.radians(125.04 - 1934.136 * t)
    apparent = math.radians(l0 + c - 0.00569 - 0.00478 * math.sin(omega))
    eps0 = 23 + (26 + (21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))) / 60) / 60
    eps = math.radians(eps0 + 0.00256 * math.cos(omega))
    decl = math.degrees(math.asin(math.sin(eps) * math.sin(apparent)))
    y = math.tan(eps / 2) ** 2
    l0r = math.radians(l0)
    eqtime = 4 * math.degrees(y * math.sin(2 * l0r) - 2 * e * math.sin(mr) +
                              4 * e * y * math.sin(mr) * math.cos(2 * l0r) -
                              0.5 * y * y * math.sin(4 * l0r) - 1.25 * e * e * math.sin(2 * mr))
    return decl, eqtime


def _utc_minutes(d, lat, lng, rising):
    """Minutes after 00:00 UTC on day d of sunrise (rising) or sunset; None if the sun doesn't
    rise or set that day (polar day or night)."""
    jd0 = _julian_day(d)
    minutes = 720.0
    for _ in range(3):   # recompute the sun's position at the event itself
        decl, eqtime = _sun(jd0 + minutes / 1440.0)
        latr, declr = math.radians(lat), math.radians(decl)
        cos_ha = (math.cos(math.radians(90.833)) / (math.cos(latr) * math.cos(declr)) -
                  math.tan(latr) * math.tan(declr))
        if not -1 <= cos_ha <= 1:
            return None
        ha = math.degrees(math.acos(cos_ha))
        minutes = 720 - 4 * (lng + (ha if rising else -ha)) - eqtime
    return minutes


def sun_times(d, lat, lng):
    """(sunrise, sunset) on day d as naive local datetimes, in this machine's time zone."""
    midnight = calendar.timegm(d.timetuple())
    result = []
    for rising in (True, False):
        minutes = _utc_minutes(d, lat, lng, rising)
        if minutes is None:
            raise ValueError("the sun doesn't rise or set at %s, %s on %s" % (lat, lng, d))
        result.append(datetime(*time.localtime(midnight + round(minutes * 60))[:6]))
    return tuple(result)


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__.split("\n\n")[1])
    day = datetime.strptime(sys.argv[3], "%Y-%m-%d").date() if len(sys.argv) == 4 else date.today()
    sunrise, sunset = sun_times(day, float(sys.argv[1]), float(sys.argv[2]))
    print(sunrise.strftime("%H:%M"), sunset.strftime("%H:%M"))
