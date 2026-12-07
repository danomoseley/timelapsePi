#!/bin/bash
# One-time setup for wildlifeDigest.py on the backup server: a Python environment with MegaDetector
# in mdenv/ next to this script, and the MegaDetector v5a model saved in mdenv/ too (MegaDetector's
# own download goes to /tmp, which a reboot clears). Safe to run again; it only adds what's missing.
#
# Needs python3 with venv (apt install python3-venv). An NVIDIA GPU with its driver installed makes
# a day's photos take ~2 minutes instead of an hour or more; without one it still works on the CPU.
# Afterwards set DETECT_MODEL="<this dir>/mdenv/md_v5a.0.1.pt" (and the other DETECT_* settings) in
# config.cfg, and add this line to the crontab that runs scheduleTimelapse.sh; it fills in the time
# each night (WILDLIFE_DIGEST_DELAY_MINUTES after the sunset finale, default 60):
#   #WILDLIFE_DIGEST_COMMAND

set -e
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")"; pwd -P)
ENV="$DIR/mdenv"
MODEL="$ENV/md_v5a.0.1.pt"

[ -x "$ENV/bin/python" ] || python3 -m venv "$ENV"
# Versions this was tested with (Dec 2026).
"$ENV/bin/pip" install --quiet megadetector==10.0.29 pillow==13.0.0

if [ ! -s "$MODEL" ]; then
    downloaded=$("$ENV/bin/python" -c '
from megadetector.detection.run_detector import try_download_known_detector
print(try_download_known_detector("MDV5A"))' | tail -1)  # it also prints status lines
    [ -s "$downloaded" ] || { echo "Model download failed: $downloaded" >&2; exit 1; }
    cp "$downloaded" "$MODEL.tmp"
    mv "$MODEL.tmp" "$MODEL"
fi

"$ENV/bin/python" -c '
import torch
print("GPU:", torch.cuda.get_device_name(0) if torch.cuda.is_available() else "none (will use the CPU, slowly)")'
echo "Model: $MODEL"
echo "Set DETECT_MODEL=\"$MODEL\" in config.cfg and add a #WILDLIFE_DIGEST_COMMAND line to the crontab."
