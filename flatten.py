#!/usr/bin/env python3
"""Flatten Jellyfin /Sessions JSON (stdin) -> one compact line (stdout).

Separate from backend.sh on purpose: a bash heredoc and piped stdin cannot
coexist — the heredoc wins and python parses its own source instead of the
response. Also makes the transform testable on its own with a saved fixture.

Zero network I/O happens here: poster_url is populated only from the local
verified, sanitized poster cache, and uncached posters emit poster_target so
the asynchronous artwork worker can fetch them after playback state publishes.
"""
import json
import math
import re
import sys
import urllib.parse

import jellyfin

# argv[1] = Jellyfin base URL for browser click-through links.
BASE = (sys.argv[1].strip().rstrip("/") if len(sys.argv) > 1 else "")
# argv[2] = API base (kept for argv compatibility; flatten.py performs no network I/O).
API_BASE = (sys.argv[2].strip().rstrip("/") if len(sys.argv) > 2 and sys.argv[2] else BASE)
# argv[3] = which endpoint answered ("lan" / "public").
ENDPOINT = (sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] in ("lan", "public") else "lan")

# 180px tall is ~2x the rendered thumbnail on a HiDPI bar.
POSTER_MAX_HEIGHT = 180

MAX_STREAMS = 25
MAX_REASONS = 12
MAX_MEDIA_STREAMS = 64
MAX_DURATION_SEC = 86400 * 365
MAX_BITRATE_BPS = 10_000_000_000  # 10 Gbps

_CTRL_RE = re.compile(r"[\x00-\x1f\x7f]+")


def clean_str(val, max_len=128, default=None):
    """Strip control characters and cap length; return `default` if non-string or empty."""
    if not isinstance(val, str):
        return default
    cleaned = _CTRL_RE.sub(" ", val).strip()
    if not cleaned:
        return default
    if len(cleaned) > max_len:
        cleaned = cleaned[:max_len].rstrip()
    return cleaned if cleaned else default


def safe_id(val):
    if isinstance(val, str) and jellyfin._SAFE_ID_RE.fullmatch(val):
        return val
    return None


def valid_web_base(base):
    """Accept https:// or loopback http:// base URLs with no userinfo, query,
    fragment, or control characters."""
    if not isinstance(base, str) or not base or jellyfin._has_ctrl(base):
        return None
    try:
        parts = urllib.parse.urlsplit(base)
        port = parts.port
    except ValueError:
        return None
    if parts.username is not None or parts.password is not None:
        return None
    if parts.query or parts.fragment:
        return None
    if port is not None and not (1 <= port <= 65535):
        return None
    if not parts.hostname:
        return None
    if parts.scheme == "https":
        return base.rstrip("/")
    if parts.scheme == "http" and jellyfin._is_loopback_host_literal(parts.hostname):
        return base.rstrip("/")
    return None


def build_web_url(web_base, npi):
    if not web_base:
        return None
    item_id = safe_id(npi.get("Id"))
    if not item_id:
        return None
    params = [("id", item_id)]
    raw_server_id = npi.get("ServerId")
    if raw_server_id is not None and raw_server_id != "":
        server_id = safe_id(raw_server_id)
        if not server_id:
            return None
        params.append(("serverId", server_id))
    return "%s/web/#/details?%s" % (web_base, urllib.parse.urlencode(params))


def poster_target(npi):
    """Return (item_id, tag) for the poster to fetch, or (None, None).

    Series poster for an episode, the item's own Primary otherwise.
    """
    series_id = safe_id(npi.get("SeriesId"))
    series_tag = safe_id(npi.get("SeriesPrimaryImageTag"))
    if npi.get("Type") == "Episode" and series_id and series_tag:
        return series_id, series_tag

    item_id = safe_id(npi.get("Id"))
    image_tags = npi.get("ImageTags")
    own_tag = safe_id(image_tags.get("Primary")) if isinstance(image_tags, dict) else None
    if item_id and own_tag:
        return item_id, own_tag

    return None, None


def ticks_to_sec(t):
    if isinstance(t, bool) or not isinstance(t, (int, float)):
        return 0
    if not math.isfinite(t) or t <= 0:
        return 0
    sec = int(t // 10_000_000)
    return min(sec, MAX_DURATION_SEC)


def safe_mbps(br):
    if isinstance(br, bool) or not isinstance(br, (int, float)):
        return None
    if not math.isfinite(br) or br < 0 or br > MAX_BITRATE_BPS:
        return None
    return round(br / 1_000_000, 1)


def main():
    try:
        sessions = json.load(sys.stdin)
        if not isinstance(sessions, list):
            raise ValueError
    except Exception:
        return 1

    safe_web_base = valid_web_base(BASE)
    streams = []

    with jellyfin.PosterBudget(max_fetches=0, budget_sec=0.0) as poster_cache:
        for s in sessions:
            if len(streams) >= MAX_STREAMS:
                break
            if not isinstance(s, dict):
                continue
            npi = s.get("NowPlayingItem")
            if not isinstance(npi, dict) or not npi:
                continue

            ps = s.get("PlayState")
            if not isinstance(ps, dict):
                ps = {}
            ti = s.get("TranscodingInfo")
            if not isinstance(ti, dict):
                ti = None

            item = clean_str(npi.get("Name"), max_len=200, default="Unknown")
            series = clean_str(npi.get("SeriesName"), max_len=160, default=None)
            if series and npi.get("Type") == "Episode":
                idx = npi.get("IndexNumber")
                pa = npi.get("ParentIndexNumber")
                if (
                    isinstance(idx, int) and not isinstance(idx, bool) and 0 <= idx <= 9999
                    and isinstance(pa, int) and not isinstance(pa, bool) and 0 <= pa <= 9999
                ):
                    ep_tag = "S%02dE%02d " % (pa, idx)
                else:
                    ep_tag = ""
                title = clean_str("%s — %s%s" % (series, ep_tag, item), max_len=256, default=item)
            else:
                year = npi.get("ProductionYear")
                if isinstance(year, int) and not isinstance(year, bool) and 1800 <= year <= 3000:
                    title = clean_str("%s (%d)" % (item, year), max_len=256, default=item)
                else:
                    title = item

            sid = safe_id(s.get("Id"))
            client_name = clean_str(s.get("Client"), max_len=128, default="?")
            supports_ctrl = bool(s.get("SupportsRemoteControl")) and bool(s.get("SupportsMediaControl"))
            controllable = bool(sid) and supports_ctrl
            if controllable:
                control_error = ""
            elif not sid:
                control_error = "invalid session id"
            else:
                control_error = clean_str(
                    "%s cannot be controlled remotely" % (client_name if client_name != "?" else "this client"),
                    max_len=160,
                    default="cannot be controlled remotely",
                )

            p_item_id, p_tag = poster_target(npi)
            cached_uri = ""
            p_target = None
            if p_item_id and p_tag:
                uri = jellyfin.lookup_cached_poster(
                    p_item_id, p_tag, max_height=POSTER_MAX_HEIGHT, budget=poster_cache
                )
                if uri:
                    cached_uri = uri
                else:
                    p_target = {"item_id": p_item_id, "tag": p_tag}

            entry = {
                "title": title,
                "user": clean_str(s.get("UserName"), max_len=128, default="?"),
                "device": clean_str(s.get("DeviceName"), max_len=128, default="?"),
                "client": client_name,
                "paused": bool(ps.get("IsPaused")),
                "position_sec": ticks_to_sec(ps.get("PositionTicks")),
                "duration_sec": ticks_to_sec(npi.get("RunTimeTicks")),
                "transcoding": ti is not None,
                "bitrate_mbps": None,
                "video_codec": None,
                "audio_codec": None,
                "reasons": [],
                "hw_accel": None,
                "video_label": None,
                "video_range": None,
                "item_id": safe_id(npi.get("Id")),
                "poster_url": cached_uri,
                "poster_target": p_target,
                "session_id": sid,
                "controllable": controllable,
                "can_seek": bool(ps.get("CanSeek")) and controllable,
                "control_error": control_error,
                "web_url": build_web_url(safe_web_base, npi),
            }

            if ti is not None:
                entry["bitrate_mbps"] = safe_mbps(ti.get("Bitrate"))
                entry["video_codec"] = clean_str(ti.get("VideoCodec"), max_len=64, default=None)
                entry["audio_codec"] = clean_str(ti.get("AudioCodec"), max_len=64, default=None)
                raw_reasons = ti.get("TranscodeReasons")
                if isinstance(raw_reasons, list):
                    reasons = []
                    for r in raw_reasons:
                        if len(reasons) >= MAX_REASONS:
                            break
                        cr = clean_str(r, max_len=64, default=None)
                        if cr:
                            reasons.append(cr)
                    entry["reasons"] = reasons
                entry["hw_accel"] = clean_str(ti.get("HardwareAccelerationType"), max_len=64, default=None)
                entry["video_direct"] = bool(ti.get("IsVideoDirect"))
                entry["audio_direct"] = bool(ti.get("IsAudioDirect"))
            else:
                media_streams = npi.get("MediaStreams")
                if isinstance(media_streams, list):
                    for ms in media_streams[:MAX_MEDIA_STREAMS]:
                        if not isinstance(ms, dict):
                            continue
                        if ms.get("Type") == "Video":
                            mbps = safe_mbps(ms.get("BitRate"))
                            if mbps is not None:
                                entry["bitrate_mbps"] = mbps
                                entry["video_codec"] = clean_str(ms.get("Codec"), max_len=64, default=None)
                                break

            media_streams = npi.get("MediaStreams")
            if isinstance(media_streams, list):
                for ms in media_streams[:MAX_MEDIA_STREAMS]:
                    if not isinstance(ms, dict) or ms.get("Type") != "Video":
                        continue
                    entry["video_range"] = clean_str(
                        ms.get("VideoRangeType") or ms.get("VideoRange"),
                        max_len=64,
                        default=None,
                    )
                    dt = clean_str(ms.get("DisplayTitle"), max_len=256, default=None)
                    if dt:
                        entry["video_label"] = clean_str(
                            dt.split(" - Dolby Vision Profile")[0],
                            max_len=256,
                            default=None,
                        )
                    break

            streams.append(entry)

    print(
        json.dumps(
            {"ok": True, "error": None, "streams": streams, "endpoint": ENDPOINT},
            separators=(",", ":"),
            allow_nan=False,
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
