#!/usr/bin/env python3
"""Daily wildlife digest for the photo archive, run on the backup server in the evening with the
Python environment setupWildlifeDigest.sh makes (scheduleTimelapse.sh sets the cron time from sunset).


For each new day in season it runs MegaDetector over the archived photos (one per minute), drops
the usual false alarms, groups what is left into visits and sends one ntfy notification with a
picture of each visit. Days with nothing found send nothing.

    wildlifeDigest.py                   process every day since the last run (normal cron use)
    wildlifeDigest.py 241226            (re)process one day
    wildlifeDigest.py 241226 --dry-run  same, but print the digest instead of sending it

Settings come from config.cfg (see config.sample.cfg, DETECT_*). Results are kept per day in
DETECT_OUT_DIR: YYMMDD.json (MegaDetector output, also the history the filters use), and for days
with visits YYMMDD-visits.json (the visits after filtering: frame names and boxes, so pictures can
be cut from the archived photos later) and YYMMDD-digest.jpg.

False alarms filtered out (tuned on 12 winters of camp photos):
- people and vehicles, and animal boxes under DETECT_MIN_CONF;
- fixed spots: a shrub or planter MegaDetector likes shows up in the same place on several days,
  or for a large part of one day;
- still objects: the exact same box in many frames is a thing, not an animal (animals move).
"""
import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.request
from collections import Counter, defaultdict
from datetime import date, datetime, timedelta

from PIL import Image, ImageDraw

import sun

SCRIPT_DIR = os.path.dirname(os.path.realpath(__file__))


def load_config(path=os.path.join(SCRIPT_DIR, "config.cfg")):
    """The KEY=VALUE settings of config.cfg, the shell-style file the scripts share."""
    config = {}
    with open(path) as f:
        for line in f:
            m = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$", line)
            if m:
                value = m.group(2).strip()
                if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                    value = value[1:-1]
                config[m.group(1)] = value
    return config


# Settings (see config.sample.cfg)
CONFIG = load_config()
PHOTO_DIR = CONFIG.get("DETECT_PHOTO_DIR", "")
OUT_DIR = CONFIG.get("DETECT_OUT_DIR", "")
MONTHS = {int(m) for m in CONFIG.get("DETECT_MONTHS", "12 1 2 3").split()}
HOURS = CONFIG.get("DETECT_HOURS", "0730-1730")
# where the camera is, for sunset (sun.py, the times schedule.sh gives the camera)
LATITUDE = float(CONFIG.get("SUNRISE_SUNSET_LATITUDE", "0") or 0)
LONGITUDE = float(CONFIG.get("SUNRISE_SUNSET_LONGITUDE", "0") or 0)
# model file saved by setupWildlifeDigest.sh; "MDV5A" makes MegaDetector download it to /tmp
MODEL = CONFIG.get("DETECT_MODEL", "") or "MDV5A"
MIN_CONF = float(CONFIG.get("DETECT_MIN_CONF", "0.6"))
CATCHUP_DAYS = int(CONFIG.get("DETECT_CATCHUP_DAYS", "3"))
NTFY_URL = CONFIG.get("NTFY_URL", "")
SITE = CONFIG.get("TIMELAPSE_IDENTIFIER", "") or os.uname().nodename

HISTORY_DAYS = 14         # days of earlier results the fixed-spot filter looks at
SPOT_GRID = 0.03          # box centres within this fraction of the frame count as the same spot
SPOT_MAX_DAYS = 3         # a spot with animals on this many days (history + today) is fixed
SPOT_MAX_FRAMES = 24      # ... or in this many frames
STILL_MAX_FRAMES = 5      # the exact same box in this many frames today is a still object
VISIT_GAP_MINUTES = 15    # hits closer than this are one visit
MAX_TILES = 10
STATE_FILE = os.path.join(OUT_DIR, "state.json")


def log(msg):
    print(msg, flush=True)
    subprocess.run(["logger", "-t", "wildlifeDigest", msg], check=False)


def day_name(d):
    return d.strftime("%y%m%d")


def frames_for(d):
    start, end = (int(x[:2]) * 60 + int(x[2:]) for x in HOURS.split("-"))
    folder = os.path.join(PHOTO_DIR, day_name(d))
    try:
        names = os.listdir(folder)
    except FileNotFoundError:
        return []
    out = []
    for n in names:
        # exactly YYMMDDHHMM.jpg: skips the *-boat.jpg close-ups and other extras
        if len(n) == 14 and n.endswith(".jpg") and n[:10].isdigit():
            minute = int(n[6:8]) * 60 + int(n[8:10])
            if start <= minute <= end:
                out.append(os.path.join(folder, n))
    return sorted(out)


def run_megadetector(frames, out_json):
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(frames, f)
        listing = f.name
    try:
        tmp_out = out_json[:-5] + ".partial.json"
        subprocess.run(["nice", "-n", "10", "ionice", "-c3", sys.executable, "-m",
                        "megadetector.detection.run_detector_batch", MODEL, listing, tmp_out,
                        "--threshold", "0.2", "--quiet"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        os.replace(tmp_out, out_json)
    except subprocess.CalledProcessError as e:
        raise RuntimeError("MegaDetector failed: " + (e.stderr or "")[-300:])
    finally:
        os.unlink(listing)


def animal_hits(path):
    """(frame name, conf, bbox) for every animal box at or above MIN_CONF in a day's results."""
    try:
        with open(path) as f:
            images = json.load(f)["images"]
    except (FileNotFoundError, ValueError, KeyError):
        return []
    return [(os.path.basename(i["file"])[:10], x["conf"], x["bbox"])
            for i in images for x in i.get("detections") or []
            if x["category"] == "1" and x["conf"] >= MIN_CONF]


def spot(b):
    return (round((b[0] + b[2] / 2) / SPOT_GRID), round((b[1] + b[3] / 2) / SPOT_GRID))


def filtered_hits(d):
    today = animal_hits(os.path.join(OUT_DIR, day_name(d) + ".json"))
    history = []
    for k in range(1, HISTORY_DAYS + 1):
        history += animal_hits(os.path.join(OUT_DIR, day_name(d - timedelta(days=k)) + ".json"))
    days, frames = defaultdict(set), Counter()
    for name, _, b in history + today:
        days[spot(b)].add(name[:6])
        frames[spot(b)] += 1
    same_box = Counter(tuple(round(v, 3) for v in b) for _, _, b in today)
    return sorted(h for h in today
                  if len(days[spot(h[2])]) < SPOT_MAX_DAYS and frames[spot(h[2])] < SPOT_MAX_FRAMES
                  and same_box[tuple(round(v, 3) for v in h[2])] < STILL_MAX_FRAMES)


def visits(hits):
    t = lambda name: datetime.strptime(name, "%y%m%d%H%M")
    groups = []
    for h in hits:
        if groups and (t(h[0]) - t(groups[-1][-1][0])).total_seconds() <= VISIT_GAP_MINUTES * 60:
            groups[-1].append(h)
        else:
            groups.append([h])
    return groups


def hhmm(name):
    return name[6:8] + ":" + name[8:10]


def describe(group):
    first, last = group[0][0], group[-1][0]
    when = hhmm(first) if first == last else hhmm(first) + "-" + hhmm(last)
    frames = len({h[0] for h in group})
    best = max(h[1] for h in group)
    return "%s  animal, %d frame%s, best %.2f" % (when, frames, "" if frames == 1 else "s", best)


def picture(d, groups, path):
    tile, cols = 320, min(5, len(groups))
    shown = groups[:MAX_TILES]
    rows = (len(shown) + cols - 1) // cols
    sheet = Image.new("RGB", (tile * cols, (tile + 22) * rows), "white")
    draw = ImageDraw.Draw(sheet)
    for i, group in enumerate(shown):
        name, conf, b = max(group, key=lambda h: h[1])
        im = Image.open(os.path.join(PHOTO_DIR, day_name(d), name + ".jpg"))
        w, h = im.size
        cx, cy = (b[0] + b[2] / 2) * w, (b[1] + b[3] / 2) * h
        size = max(b[2] * w, b[3] * h) * 3 + w * 0.06
        x0, y0 = max(0, cx - size / 2), max(0, cy - size / 2)
        crop = im.crop((int(x0), int(y0), int(min(w, x0 + size)), int(min(h, y0 + size))))
        ImageDraw.Draw(crop).rectangle([b[0] * w - x0, b[1] * h - y0, (b[0] + b[2]) * w - x0,
                                        (b[1] + b[3]) * h - y0], outline="red", width=3)
        x, y = (i % cols) * tile, (i // cols) * (tile + 22)
        sheet.paste(crop.resize((tile, tile)), (x, y + 22))
        draw.text((x + 4, y + 5), "%s  %.2f" % (hhmm(name), conf), fill="black")
    sheet.save(path, quality=82)


def ntfy(title, message, attachment=None, priority="default", tags="deer"):
    if not NTFY_URL:
        return
    headers = {"Title": title, "Priority": priority, "Tags": tags}
    if attachment:
        try:
            with open(attachment, "rb") as f:
                body = f.read()
            headers.update({"Message": message.replace("\n", "\\n"),
                            "Filename": os.path.basename(attachment)})
            urllib.request.urlopen(urllib.request.Request(NTFY_URL, data=body, method="PUT",
                                                          headers=headers), timeout=60)
            return
        except Exception as e:  # attachments disabled or too big: send the text alone
            log("ntfy attachment failed (%s), sending text only" % e)
            headers.pop("Message", None)
            headers.pop("Filename", None)
    urllib.request.urlopen(urllib.request.Request(NTFY_URL, data=message.encode(), headers=headers),
                           timeout=60)


def minutes_hhmm(minute):
    """Minutes after midnight as HH:MM (hhmm() above takes a photo name)."""
    return "%02d:%02d" % divmod(minute, 60) if minute >= 0 else "none"


def last_photo_minute(d):
    """The minute by which day d's photos are surely in: sunset (the camera shoots until a few
    minutes after it; schedule.sh, same sun.py times), or the end of DETECT_HOURS if that's earlier.
    Sunset itself, not the camera's stop: the buffer after it is set in the camera Pi's config."""
    hours_end = int(HOURS.split("-")[1][:2]) * 60 + int(HOURS.split("-")[1][2:])
    if not (LATITUDE or LONGITUDE):
        return hours_end - 10
    sunset = sun.sun_times(d, LATITUDE, LONGITUDE)[1]
    return min(hours_end - 10, sunset.hour * 60 + sunset.minute)


def day_ready(d, frames, today):
    """(ready, last photo minute, expected minute). Today's and yesterday's photos may still be
    arriving (the camera Pi offline with a backlog): wait until they reach sunset."""
    last = max((int(f[-8:-6]) * 60 + int(f[-6:-4]) for f in frames), default=-1)
    expected = last_photo_minute(d)
    return d < today - timedelta(days=1) or last >= expected, last, expected


def process(d, dry_run=False):
    """Returns False if the day isn't ready yet (photos still arriving)."""
    name = day_name(d)
    frames = frames_for(d)
    ready, last, expected = day_ready(d, frames, date.today())
    if not ready and not dry_run:
        log("%s: photos only up to %s so far (sunset %s), trying again next run"
            % (name, minutes_hhmm(last), minutes_hhmm(expected)))
        return False
    if not frames:
        log("%s: no photos, skipped" % name)
        return True
    out_json = os.path.join(OUT_DIR, name + ".json")
    started = time.time()
    run_megadetector(frames, out_json)
    groups = visits(filtered_hits(d))
    log("%s: %d frames checked in %ds, %d visit(s)" % (name, len(frames), time.time() - started,
                                                      len(groups)))
    save_visits(name, len(frames), groups)
    if not groups:
        return True
    pic = os.path.join(OUT_DIR, name + "-digest.jpg")
    picture(d, groups, pic)
    title = "%s wildlife %s: %d visit%s" % (SITE, d.strftime("%b %-d"), len(groups),
                                            "" if len(groups) == 1 else "s")
    message = "\n".join(describe(g) for g in groups)
    if len(groups) > MAX_TILES:
        message += "\n(picture shows the first %d)" % MAX_TILES
    if dry_run:
        print(title + "\n" + message + "\npicture: " + pic)
    else:
        ntfy(title, message, pic)
    return True


def save_visits(name, frames_checked, groups):
    """YYMMDD-visits.json: the filtered visits, boxes as MegaDetector gives them (x, y, width,
    height as fractions of the frame). Removed if a re-run finds none."""
    path = os.path.join(OUT_DIR, name + "-visits.json")
    if not groups:
        if os.path.exists(path):
            os.unlink(path)
        return
    data = {"day": name, "frames_checked": frames_checked, "min_conf": MIN_CONF,
            "visits": [{"start": g[0][0], "end": g[-1][0], "frames": len({h[0] for h in g}),
                        "best_conf": round(max(h[1] for h in g), 3),
                        "hits": [{"frame": f, "conf": round(c, 3), "bbox": [round(v, 4) for v in b]}
                                 for f, c, b in g]}
                       for g in groups]}
    with open(path + ".tmp", "w") as f:
        json.dump(data, f, indent=1)
    os.replace(path + ".tmp", path)


def load_state():
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return {}


def save_state(state):
    with open(STATE_FILE + ".tmp", "w") as f:
        json.dump(state, f)
    os.replace(STATE_FILE + ".tmp", STATE_FILE)


def main():
    if not PHOTO_DIR or not OUT_DIR:
        sys.exit("DETECT_PHOTO_DIR and DETECT_OUT_DIR must be set in config.cfg")
    os.makedirs(OUT_DIR, exist_ok=True)
    lock = open("/tmp/timelapsePi-wildlife.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("Another wildlifeDigest.py is running")
        return
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    dry_run = "--dry-run" in sys.argv
    if args:
        process(datetime.strptime(args[0], "%y%m%d").date(), dry_run)
        return

    state = load_state()
    today = date.today()
    first = today - timedelta(days=CATCHUP_DAYS - 1)
    if state.get("last_day"):
        first = max(first, datetime.strptime(state["last_day"], "%y%m%d").date() + timedelta(days=1))
    try:
        d = first
        while d <= today:
            if d.month in MONTHS and not process(d):
                break
            state["last_day"] = day_name(d)
            save_state(state)
            d += timedelta(days=1)
    except Exception as e:
        log("failed: %s" % e)
        if not state.get("failed"):
            ntfy("Wildlife digest failed", "%s: %s" % (os.uname().nodename, str(e)[:400]),
                 priority="high", tags="warning")
            state["failed"] = True
            save_state(state)
        sys.exit(1)
    if state.pop("failed", False):
        ntfy("Wildlife digest working again", os.uname().nodename + ": the digest runs again.",
             tags="white_check_mark")
        save_state(state)


if __name__ == "__main__":
    main()
