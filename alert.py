#!/usr/bin/env python3
"""Send an alert to ntfy (NTFY_URL in config.cfg), as pullAlert.sh does on the backup server.

    alert.py "Title" ["more lines" ...]      send one (a test, or from a shell script)

takeVid.py sends its alerts (camera Pi low on disk, recordings not being pulled) through send().
Replaced Gmail in Dec 2026. Works with Python 3.7 (the camera Pi's).
"""
import json
import os
import re
import sys
import urllib.request

PRIORITIES = {'min': 1, 'low': 2, 'default': 3, 'high': 4, 'urgent': 5}


def send(url, lines, priority='high', tags=('camera',)):
    """POST lines to the ntfy topic url (https://ntfy.sh/<topic>); the first line is the title.
    Prints instead when url is empty. Raises on failure, so callers can retry later."""
    if not url:
        print('Alert (NTFY_URL not set): %s' % lines[0], flush=True)
        return False
    server, topic = url.rstrip('/').rsplit('/', 1)
    body = {'topic': topic, 'title': lines[0], 'message': '\n'.join(lines[1:]) or lines[0],
            'priority': PRIORITIES.get(priority, 4), 'tags': list(tags)}
    # JSON publishing (POST to the server root) keeps non-ASCII text intact; headers can't.
    request = urllib.request.Request(server, data=json.dumps(body).encode(),
                                     headers={'Content-Type': 'application/json'})
    urllib.request.urlopen(request, timeout=30).close()
    return True


def config_url(path=os.path.join(os.path.dirname(os.path.realpath(__file__)), 'config.cfg')):
    """NTFY_URL from config.cfg (shell-style KEY="value")."""
    with open(path) as f:
        for line in f:
            m = re.match(r'\s*NTFY_URL=(.*)$', line)
            if m:
                return m.group(1).strip().strip('"\'')
    return ''


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit(__doc__.split('\n\n')[1])
    try:
        sent = send(config_url(), sys.argv[1:])
    except Exception as e:
        sys.exit('ntfy error: %s: %s' % (type(e).__name__, e))
    print('sent' if sent else 'not sent (NTFY_URL not set in config.cfg)')
