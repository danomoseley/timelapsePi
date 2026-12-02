#!/usr/bin/env python3

import glob
import shutil
import signal
import sys
import time
from picamera import PiCamera, PiCameraCircularIO
import boto3
from io import BytesIO
import os
import re
from datetime import datetime, timedelta
from PIL import Image
import multiprocessing
from botocore.exceptions import ClientError, EndpointConnectionError
import numpy as np
import picamera.array
import smtplib
from email.mime.application import MIMEApplication
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText
from email.utils import COMMASPACE, formatdate

video_start_time = None
SCRIPT_DIR = os.path.dirname(os.path.realpath(__file__))

def load_config(path=os.path.join(SCRIPT_DIR, 'config.cfg')):
    """The KEY=VALUE settings of config.cfg, the shell-style file the scripts share."""
    config = {}
    with open(path) as f:
        for line in f:
            m = re.match(r'\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$', line)
            if m:
                value = m.group(2).strip()
                if len(value) >= 2 and value[0] == value[-1] and value[0] in '"\'':
                    value = value[1:-1]
                config[m.group(1)] = value
    return config

# Settings (see config.sample.cfg)
CONFIG = load_config()
S3_BUCKET = CONFIG.get('S3_BUCKET')                        # latest picture uploads; unset = none
VID_DIR = CONFIG.get('VID_DIR', os.path.join(SCRIPT_DIR, 'vid'))
ALERT_EMAIL_USER = CONFIG.get('ALERT_EMAIL_USER')          # Gmail login; unset = no alert emails
ALERT_EMAIL_PASSWORD = CONFIG.get('ALERT_EMAIL_PASSWORD')  # a Gmail app password
ALERT_EMAIL_FROM = CONFIG.get('ALERT_EMAIL_FROM', ALERT_EMAIL_USER)
ALERT_EMAIL_TO = CONFIG.get('ALERT_EMAIL_TO', ALERT_EMAIL_USER)


# systemd stops the service with SIGTERM (the crontab stop at sunset). Python's default for SIGTERM
# kills the process without running finally blocks, which left the last segment named
# .h264~incomplete, a name make.sh never pulls. Exiting through SystemExit runs the finally below,
# which stops the recording and renames the file.
signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(0))

# Leftovers from an earlier run (only one copy of this script runs, so nothing is still writing
# them). make.sh only pulls and converts today's recordings, so anything from a previous day (a
# crash, a late stop, days without network) would sit here until the disk fills: delete it.
# Today's segment cut short by a crash or power loss gets its final name so make.sh picks it up.
today = datetime.now().strftime("%y%m%d")
for leftover in sorted(glob.glob(os.path.join(VID_DIR, '*.h264*'))):
    name = os.path.basename(leftover)
    if not name.startswith(today):
        os.remove(leftover)
        print(f"Deleted {name}: from a previous day, make.sh only converts today's", flush=True)
    elif name.endswith('~incomplete'):
        os.rename(leftover, leftover[:-len('~incomplete')])

def sendAlertEmail(errors, attachments=None):
    if not (ALERT_EMAIL_USER and ALERT_EMAIL_PASSWORD):
        print(f"Alert (email not configured): {errors[0]}", flush=True)
        return
    
    msg = MIMEMultipart()

    d = datetime.now().strftime("%m/%d/%Y, %H:%M:%S.%f")

    fromaddr = ALERT_EMAIL_FROM
    msg['From'] = fromaddr 
    toaddrs = [a.strip() for a in ALERT_EMAIL_TO.split(',')]
    msg['To'] = COMMASPACE.join(toaddrs)
    msg['Date'] = formatdate(localtime=True)
    msg['Subject'] = f'[ALERT {errors[0]}'
    msg.attach(MIMEText('\n'.join(errors)))
    
    for f in attachments or []:
        part = MIMEApplication(
            f,
            Name='motion.png'
        )
        part['Content-Disposition'] = 'attachment; filename="motion.png"'
        msg.attach(part)
    server = smtplib.SMTP('smtp.gmail.com:587')
    server.starttls()
    server.login(ALERT_EMAIL_USER, ALERT_EMAIL_PASSWORD)
    server.sendmail(fromaddr, toaddrs, msg.as_string())
    server.quit()

def upload_file(previous_file):
    previous_filename = os.path.basename(previous_file)
    client = boto3.session.Session().client('s3')
    client.put_object(
        Body=open(previous_file,'rb'),
        Bucket=S3_BUCKET,
        Key=previous_filename,
        ContentType='video/h264'
    )

# --- Checks run at every segment split (every 5 minutes) ---
# Nothing pulling: make.sh on the server pulls finished segments every 10 minutes during the day.
# An old finished segment means it isn't (server down, network down, rsync failing): email once.
STALE_ALERT_MINUTES = 60
# Low disk: one day of recordings is ~25-30 GB in winter, more on long summer days. Below this much
# free space, delete the oldest finished segments so the camera keeps recording.
MIN_FREE_BYTES = 3 * 1024**3

pull_alert_sent = False
low_disk_alert_day = None

def finished_segments():
    """Finished segments, oldest first (names are yymmddHHMM.h264)."""
    return sorted(glob.glob(os.path.join(VID_DIR, '*.h264')))

def free_low_disk():
    global low_disk_alert_day
    deleted = []
    segments = finished_segments()
    while segments and shutil.disk_usage(VID_DIR).free < MIN_FREE_BYTES:
        oldest = segments.pop(0)
        os.remove(oldest)
        deleted.append(os.path.basename(oldest))
        print(f"Low disk space: deleted {os.path.basename(oldest)}", flush=True)
    today = datetime.now().strftime("%y%m%d")
    if deleted and low_disk_alert_day != today:
        sendAlertEmail([f"Camera Pi low on disk space, deleted {len(deleted)} recordings",
                        'Deleted: ' + ', '.join(deleted),
                        'Is make.sh pulling the recordings?'])
        low_disk_alert_day = today

def check_pulls():
    global pull_alert_sent
    segments = finished_segments()
    age_minutes = (time.time() - os.path.getmtime(segments[0])) / 60 if segments else 0
    if age_minutes > STALE_ALERT_MINUTES:
        if not pull_alert_sent:
            sendAlertEmail([f"Camera recordings not being pulled for {age_minutes:.0f} minutes",
                            f"Oldest waiting: {os.path.basename(segments[0])}, {len(segments)} waiting",
                            'Is media.home (make.sh) up and able to reach the camera Pi?'])
            pull_alert_sent = True
    elif pull_alert_sent:
        sendAlertEmail(['Camera recordings are being pulled again'])
        pull_alert_sent = False

def run_checks():
    for check in (free_low_disk, check_pulls):
        try:
            check()
        except Exception as e:   # e.g. no network for the email; try again at the next split
            print(f"{check.__name__} failed: {e}", flush=True)

class DetectMotion(picamera.array.PiMotionAnalysis):
    def analyze(self, a):
        motion_time = time.perf_counter() - video_start_time
        a = np.sqrt(
            np.square(a['x'].astype(float)) +
            np.square(a['y'].astype(float))
            ).clip(0, 255).astype(np.uint8)
        # If there're more than 10 vectors with a magnitude greater
        # than 60, then say we've detected motion
        if (a > 60).sum() > 10:
            img = Image.fromarray(a)
            imageFile = BytesIO()
            img.save(imageFile, format='PNG')
            timestamp = str(timedelta(seconds=motion_time))
            sendAlertEmail([f"Motion detected! Video timestamp: {timestamp}"], attachments=[imageFile.getvalue()])

class SkipUpload(Exception):
    pass

client = boto3.client('s3')

with PiCamera() as camera:
    with DetectMotion(camera) as output:
        camera.resolution = (1640, 1232)
        #camera.resolution = (3280,2464)

        camera.start_preview()
        time.sleep(5)
        date_str = datetime.now().strftime("%y%m%d")
        time_str = datetime.now().strftime("%y%m%d%H%M")

        current_video_filename = os.path.join(VID_DIR, f'{time_str}.h264~incomplete')
        #camera.start_recording(output_file, motion_output=output)
        camera.start_recording(current_video_filename, format='h264')

        video_start_time = time.perf_counter()
        current_video_start_time = video_start_time
        client = boto3.client('s3')
        try:
            while True:
                tik = time.perf_counter()
                if tik - current_video_start_time > 60*5:
                    cur_time_str = datetime.now().strftime("%y%m%d%H%M")
                    previous_video_filename = current_video_filename
                    current_video_filename = os.path.join(VID_DIR, f'{cur_time_str}.h264~incomplete')
                    camera.split_recording(current_video_filename, format='h264')
                    # Temporarily delete video files until server is back
                    # os.remove(previous_video_filename)
                    os.rename(previous_video_filename, previous_video_filename.replace('~incomplete',''))
                    current_video_start_time = time.perf_counter()
                    run_checks()

                try:
                    if not S3_BUCKET:
                        raise SkipUpload
                    time_str = datetime.now().strftime("%y%m%d%H%M")
                    my_stream = BytesIO()
                    camera.capture(my_stream, 'jpeg', use_video_port=True)
                    my_stream.seek(0)

                    cache_until = datetime.utcnow() + timedelta(minutes=1)
                    client.put_object(
                        Body=my_stream,
                        Bucket=S3_BUCKET,
                        Key='latest_pic.jpg',
                        ContentType='image/jpeg',
                        Expires=cache_until
                    )
                    my_stream.seek(0)
#                    client.put_object(
#                        Body=my_stream,
#                        Bucket=S3_BUCKET,
#                        Key=f"archive/photo/{date_str}/{time_str}.jpg",
#                        ContentType='image/jpeg',
#                        Expires=cache_until
#                    )

                    image = Image.open(my_stream)
                    image.thumbnail((600,450))
                    my_stream = BytesIO()
                    image.save(my_stream, format=image.format)
                    my_stream.seek(0)

                    client.put_object(
                        Body=my_stream,
                        Bucket=S3_BUCKET,
                        Key="latest_pic_thumb.jpg",
                        ContentType='image/jpeg',
                        Expires=cache_until
                    )
                except SkipUpload:
                    pass
                except ClientError as e:
                    print(f"Unexpected ClientError: {e}")
                except EndpointConnectionError as e:
                    print("Unexcepted EndpointConnectionError: {e}")

                elapsed = time.perf_counter() - tik
                #print(elapsed)
                camera.wait_recording(60-elapsed)
        finally:
            camera.stop_recording()
            os.rename(current_video_filename, current_video_filename.replace('~incomplete',''))
