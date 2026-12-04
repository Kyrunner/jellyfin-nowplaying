#!/usr/bin/env python3
"""Send one command to a Jellyfin session. Prints {"ok":true} or {"ok":false,"error":...}.

Never prints the resulting state: the command is fire-and-confirm, and the next poll
is the authority on what actually happened. A command that reported its own idea of
the result would disagree with the bar the moment the client did something else.

Playback and general commands are DIFFERENT routes on Jellyfin:
    POST /Sessions/<id>/Playing/<PlayPause|Stop|NextTrack|PreviousTrack|Seek>
    POST /Sessions/<id>/Command/<VolumeUp|VolumeDown|ToggleMute|...>
Sending a transport verb to /Command 404s and vice versa, so the two are kept apart
rather than string-joined into one path.
"""

import json
import math
import sys
import urllib.error
import urllib.parse

import jellyfin

SEEK_SECONDS = 30
TICKS_PER_SEC = 10_000_000
MAX_TICKS = 86400 * 365 * TICKS_PER_SEC

# /Sessions/<id>/Playing/<verb>
PLAYING = {
    "playpause": "PlayPause",
    "stop": "Stop",
    "next": "NextTrack",
    "previous": "PreviousTrack",
}

# /Sessions/<id>/Command/<verb>
COMMAND = {
    "volup": "VolumeUp",
    "voldown": "VolumeDown",
    "mute": "ToggleMute",
}


def fail(msg):
    print(json.dumps({"ok": False, "error": str(msg)}, allow_nan=False))
    return 1


def load_config():
    cfg = jellyfin.load_config()
    if not cfg["url"] or not cfg["token"]:
        raise ValueError("bad config")
    return cfg


def post(cfg, path):
    # Same primary-then-public road as the poll, so a button pressed away from
    # home reaches the same Jellyfin the popup is showing. jellyfin.request()
    # only fails over non-idempotent POSTs if the first endpoint fails before
    # any HTTP request bytes are sent, so a lost response never retries on the
    # alternate endpoint and cannot double-skip or double-toggle.
    jellyfin.request(cfg, path, method="POST")


def _safe_ticks(val):
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return 0
    if not math.isfinite(val) or val < 0:
        return 0
    return min(int(val), MAX_TICKS)


def session_position_ticks(cfg, session_id):
    """Current PositionTicks for one session, for relative seeking.

    Jellyfin's Seek endpoint is ABSOLUTE only, so a 30s skip has to be computed from
    a fresh position. Read here rather than passed down from QML: the panel's number
    is up to one poll interval stale, and seeking from a stale base would drift by
    however long ago the last poll was.
    """
    sessions = jellyfin.request(cfg, "/Sessions")
    if not isinstance(sessions, list):
        raise ValueError("bad response")
    for s in sessions:
        if not isinstance(s, dict):
            continue
        if s.get("Id") != session_id:
            continue
        npi = s.get("NowPlayingItem")
        if not isinstance(npi, dict) or not npi:
            raise ValueError("nothing is playing")
        ps = s.get("PlayState")
        if not isinstance(ps, dict):
            ps = {}
        if not ps.get("CanSeek"):
            raise ValueError("this client cannot seek")
        pos = _safe_ticks(ps.get("PositionTicks"))
        runtime = _safe_ticks(npi.get("RunTimeTicks"))
        return pos, runtime
    raise ValueError("that session is gone")


def main(argv):
    if len(argv) != 2:
        return fail("usage: control.py <session_id> <action>")
    session_id, action = argv

    if not isinstance(session_id, str) or not jellyfin._SAFE_ID_RE.fullmatch(session_id):
        return fail("invalid session id")

    try:
        cfg = load_config()
    except ValueError as e:
        return fail(e)

    quoted_id = urllib.parse.quote(session_id, safe="")

    try:
        if action in PLAYING:
            post(cfg, "/Sessions/%s/Playing/%s" % (quoted_id, PLAYING[action]))
        elif action in COMMAND:
            post(cfg, "/Sessions/%s/Command/%s" % (quoted_id, COMMAND[action]))
        elif action in ("back30", "fwd30"):
            pos, runtime = session_position_ticks(cfg, session_id)
            delta = SEEK_SECONDS * TICKS_PER_SEC * (1 if action == "fwd30" else -1)
            target = max(0, pos + delta)
            if runtime:
                # Seeking past the end is how you make a client stop dead rather than
                # advance; clamp just short of it instead.
                target = min(target, max(0, runtime - TICKS_PER_SEC))
            post(
                cfg,
                "/Sessions/%s/Playing/Seek?%s" % (
                    quoted_id, urllib.parse.urlencode({"seekPositionTicks": target})
                ),
            )
        else:
            return fail("unknown action %r" % action)
    except jellyfin.AuthError:
        return fail("auth failed")
    except jellyfin.EndpointRefused as e:
        return fail(e)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return fail("that session is gone")
        return fail("http %d" % e.code)
    except TimeoutError:
        return fail("timed out")
    except ValueError as e:
        return fail(e)
    except Exception:
        return fail("unreachable")

    print(json.dumps({"ok": True, "error": ""}, allow_nan=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
