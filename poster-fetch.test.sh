#!/usr/bin/env bash
# Decoupled async artwork fetching, strict image sanitization & metadata
# stripping, safe caching, wall-clock deadlines, and QML guards.
#
#   bash poster-fetch.test.sh
#
# Needs no real Jellyfin server or credentials -- runs against local stubs on
# 127.0.0.1 with synthetic test fixtures.
set -u

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'kill ${STUB_PID:-} 2>/dev/null; rm -rf "$WORK"' EXIT
export XDG_STATE_HOME="$WORK/state"

PORT="${JELLYFIN_POSTER_TEST_PORT:-8842}"
TLS_PORT=$((PORT + 1))
CATCH_PORT=$((PORT + 2))
GOOD_TOKEN="postertest-token-0123456789abcdef"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=127.0.0.1" \
  -addext "subjectAltName=IP:127.0.0.1" -keyout "$WORK/key.pem" -out "$WORK/cert.pem" >/dev/null 2>&1
export SSL_CERT_FILE="$WORK/cert.pem"

export STUB_PORT="$PORT" TLS_PORT CATCH_PORT STUB_TOKEN="$GOOD_TOKEN"
export STUB_CERT="$WORK/cert.pem" STUB_CERTKEY="$WORK/key.pem"
export STATE_JSON="$WORK/stub-state.json"

python3 - <<'PY' &
import http.server, json, os, re, ssl, struct, threading, time, urllib.parse, zlib

PORT = int(os.environ["STUB_PORT"])
TLS_PORT = int(os.environ["TLS_PORT"])
CATCH_PORT = int(os.environ["CATCH_PORT"])
TOKEN = os.environ["STUB_TOKEN"]
STATE_PATH = os.environ["STATE_JSON"]


def png_chunk(ctype, body):
    crc = zlib.crc32(ctype + body) & 0xFFFFFFFF
    return struct.pack(">I", len(body)) + ctype + body + struct.pack(">I", crc)


def make_png(w=2, h=3, color=(20, 40, 80), extra_chunks=()):
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + bytes(color) * w for _ in range(h))
    idat = zlib.compress(raw)
    chunks = [png_chunk(b"IHDR", ihdr)]
    for ct, bd in extra_chunks:
        chunks.append(png_chunk(ct, bd))
    chunks.append(png_chunk(b"IDAT", idat))
    chunks.append(png_chunk(b"IEND", b""))
    return b"\x89PNG\r\n\x1a\n" + b"".join(chunks)


def make_jpeg(w=120, h=180, with_meta=False):
    sof0 = struct.pack(">BHHB", 8, h, w, 1) + b"\x01\x11\x00"
    sos = b"\x01\x01\x00\x00\x3f\x00"
    parts = [b"\xff\xd8"]
    if with_meta:
        exif = b"Exif\x00\x00SECRET_CAMERA_META"
        parts.append(b"\xff\xe1" + struct.pack(">H", len(exif) + 2) + exif)
        com = b"SECRET_COMMENT_DATA"
        parts.append(b"\xff\xfe" + struct.pack(">H", len(com) + 2) + com)
    parts.append(b"\xff\xc0" + struct.pack(">H", len(sof0) + 2) + sof0)
    parts.append(b"\xff\xda" + struct.pack(">H", len(sos) + 2) + sos)
    parts.append(b"\x12\xff\x00\x34\xff\xd0\x56")
    parts.append(b"\xff\xd9")
    return b"".join(parts)


def make_png_bomb(w=30000, h=30000):
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + png_chunk(b"IDAT", b"\x78\x9c\x03\x00\x00\x00\x00\x01") + png_chunk(b"IEND", b"")


VALID_PNG = make_png(2, 3, (10, 20, 30), extra_chunks=[(b"tEXt", b"Comment\x00SECRET_PNG_META")])
VALID_PNG_2 = make_png(2, 3, (90, 80, 70))
VALID_JPG = make_jpeg(120, 180, with_meta=True)
BOMB_PNG = make_png_bomb(30000, 30000)

LOCK = threading.Lock()
STATE = {
    "sessions": [],
    "image_requests": [],
    "caught": 0,
}


def save_state():
    with open(STATE_PATH, "w") as f:
        json.dump(STATE, f)


save_state()


def token_of(h):
    m = re.search(r'Token="([^"]*)"', h.headers.get("Authorization", ""))
    return m.group(1) if m else ""


class StubHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        if self.path == "/__set_sessions":
            ln = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(ln)
            with LOCK:
                STATE["sessions"] = json.loads(raw.decode("utf-8"))
                STATE["image_requests"] = []
                STATE["caught"] = 0
                save_state()
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path == "/Sessions":
            if token_of(self) != TOKEN:
                self.send_response(401)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            with LOCK:
                body = json.dumps(STATE["sessions"]).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        if parsed.path.startswith("/Items/") and parsed.path.endswith("/Images/Primary"):
            parts = parsed.path.split("/")
            item_id = parts[2]
            qs = urllib.parse.parse_qs(parsed.query)
            tag = (qs.get("tag") or [""])[0]
            with LOCK:
                STATE["image_requests"].append({
                    "item_id": item_id,
                    "tag": tag,
                    "auth": self.headers.get("Authorization") or "",
                })
                save_state()

            if item_id == "movie_png" or item_id.startswith("bulk_"):
                body = VALID_PNG_2 if tag == "tag2" else VALID_PNG
                self._send_bytes(200, "image/png", body)
            elif item_id == "series_jpg":
                self._send_bytes(200, "image/jpeg", VALID_JPG)
            elif item_id == "slow_body":
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
                self.send_header("Content-Length", str(len(VALID_PNG) + 200))
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                try:
                    for b in VALID_PNG[:16]:
                        self.wfile.write(bytes([b]))
                        self.wfile.flush()
                        time.sleep(0.05)
                    for _ in range(200):
                        self.wfile.write(b"\x00")
                        self.wfile.flush()
                        time.sleep(0.05)
                except OSError:
                    pass
            elif item_id == "slow_headers":
                self.close_connection = True
                try:
                    self.wfile.write(b"HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n")
                    self.wfile.flush()
                    for i in range(200):
                        time.sleep(0.05)
                        self.wfile.write(("X-Pad-%d: a\r\n" % i).encode("ascii"))
                        self.wfile.flush()
                    self.wfile.write(b"Content-Length: 0\r\n\r\n")
                    self.wfile.flush()
                except OSError:
                    pass
            elif item_id.startswith("hang_"):
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                try:
                    for _ in range(200):
                        self.wfile.write(b"\x89")
                        self.wfile.flush()
                        time.sleep(0.05)
                except OSError:
                    pass
            elif item_id == "oversized_cl":
                body = VALID_PNG + (b"x" * (1200 * 1024))
                self._send_bytes(200, "image/png", body)
            elif item_id == "oversized_stream":
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                try:
                    self.wfile.write(VALID_PNG)
                    chunk = b"\x00" * 65536
                    for _ in range(24):
                        self.wfile.write(chunk)
                        self.wfile.flush()
                except OSError:
                    pass
            elif item_id == "svg_disguised":
                self._send_bytes(200, "image/png", b'<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>')
            elif item_id == "html_payload":
                self._send_bytes(200, "text/html", b"<html><body>not an image</body></html>")
            elif item_id == "truncated_png":
                self._send_bytes(200, "image/png", VALID_PNG[:-12])
            elif item_id == "bomb_png":
                self._send_bytes(200, "image/png", BOMB_PNG)
            elif item_id == "redir_poster":
                self.send_response(302)
                self.send_header("Location", "http://127.0.0.1:%d/caught" % CATCH_PORT)
                self.send_header("Content-Length", "0")
                self.end_headers()
            else:
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()
            return

        self.send_response(404)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _send_bytes(self, code, ctype, body):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass

    def log_message(self, *a):
        pass


class CatchHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with LOCK:
            STATE["caught"] += 1
            save_state()
        self.send_response(200)
        self.send_header("Content-Type", "image/png")
        self.send_header("Content-Length", str(len(VALID_PNG)))
        self.end_headers()
        self.wfile.write(VALID_PNG)

    def log_message(self, *a):
        pass


def serve(port, handler, tls=False):
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    if tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(os.environ["STUB_CERT"], os.environ["STUB_CERTKEY"])
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    threading.Thread(target=srv.serve_forever, daemon=True).start()


serve(PORT, StubHandler)
serve(TLS_PORT, StubHandler, tls=True)
serve(CATCH_PORT, CatchHandler)
threading.Event().wait()
PY
STUB_PID=$!

for p in "$PORT" "$TLS_PORT" "$CATCH_PORT"; do
  for _ in $(seq 30); do
    (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && break
    read -r -t 0.1 < /dev/zero 2>/dev/null || true
  done
done

python3 - "$PLUGIN" "$WORK" "$PORT" "$TLS_PORT" "$GOOD_TOKEN" "$STATE_JSON" <<'PY'
import hashlib, json, os, pathlib, re, shutil, socket, struct, subprocess, sys, time, urllib.parse, urllib.request, zlib

PLUGIN, WORK, PORT, TLS_PORT, TOKEN, STATE_JSON = sys.argv[1:7]
PORT = int(PORT)
TLS_PORT = int(TLS_PORT)
sys.path.insert(0, PLUGIN)
import jellyfin

PASS = 0
FAIL = 0


def check(name, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1
        print(f"  ok    {name}")
    else:
        FAIL += 1
        print(f"  FAIL  {name}" + (f" ({detail})" if detail else ""))


def set_sessions(sessions):
    req = urllib.request.Request(
        f"http://127.0.0.1:{PORT}/__set_sessions",
        data=json.dumps(sessions).encode("utf-8"),
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=2):
        pass


def read_stub_state():
    return json.load(open(STATE_JSON))


def run_backend(cfg, *args):
    cfg_path = os.path.join(WORK, "config.json")
    with open(cfg_path, "w") as f:
        json.dump(cfg, f)
    env = os.environ.copy()
    env["OMARCHY_JELLYFIN_CONFIG"] = cfg_path
    proc = subprocess.run(
        ["bash", os.path.join(PLUGIN, "backend.sh"), *args],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode, json.loads(proc.stdout.strip())


def clear_posters():
    pdir = os.path.join(os.environ["XDG_STATE_HOME"], "omarchy-jellyfin", "posters")
    shutil.rmtree(pdir, ignore_errors=True)
    return pdir


def uri_to_path(uri):
    parsed = urllib.parse.urlsplit(uri)
    return urllib.parse.unquote(parsed.path)


def png_chunk(ctype, body):
    crc = zlib.crc32(ctype + body) & 0xFFFFFFFF
    return struct.pack(">I", len(body)) + ctype + body + struct.pack(">I", crc)


def make_png(w=2, h=3, color_type=2, bit_depth=8, interlace=0, extra_before=(), extra_after=(), raw_override=None, plte=None, trns=None):
    ihdr = struct.pack(">IIBBBBB", w, h, bit_depth, color_type, 0, 0, interlace)
    if raw_override is not None:
        raw = raw_override
    else:
        expected = jellyfin._png_expected_size(w, h, color_type, bit_depth, interlace)
        raw = b"\x00" * expected
    idat = zlib.compress(raw)
    chunks = [png_chunk(b"IHDR", ihdr)]
    for ct, bd in extra_before:
        chunks.append(png_chunk(ct, bd))
    if plte is not None:
        chunks.append(png_chunk(b"PLTE", plte))
    if trns is not None:
        chunks.append(png_chunk(b"tRNS", trns))
    chunks.append(png_chunk(b"IDAT", idat))
    for ct, bd in extra_after:
        chunks.append(png_chunk(ct, bd))
    chunks.append(png_chunk(b"IEND", b""))
    return b"\x89PNG\r\n\x1a\n" + b"".join(chunks)


def webp_chunk(cid, payload):
    pad = b"\x00" if (len(payload) & 1) else b""
    return cid + struct.pack("<I", len(payload)) + payload + pad


def wrap_webp(chunks_bytes):
    body = b"WEBP" + chunks_bytes
    return b"RIFF" + struct.pack("<I", len(body)) + body


LAN_CFG = {"url": f"http://127.0.0.1:{PORT}", "token": TOKEN}
PUBLIC_CFG = {"url": "http://127.0.0.1:1", "token": TOKEN, "public_url": f"https://127.0.0.1:{TLS_PORT}"}

print("decoupled poll + async artwork worker:")
pdir = clear_posters()
set_sessions([{
    "Id": "sess1",
    "UserName": "viewer",
    "DeviceName": "Living Room",
    "Client": "Player",
    "SupportsRemoteControl": True,
    "SupportsMediaControl": True,
    "PlayState": {"IsPaused": False, "PositionTicks": 0, "CanSeek": True},
    "NowPlayingItem": {
        "Id": "movie_png",
        "Name": "Sample Film",
        "Type": "Movie",
        "ProductionYear": 1968,
        "RunTimeTicks": 36000000000,
        "ImageTags": {"Primary": "tag1"},
    },
}])
rc, out = run_backend(LAN_CFG)
st = read_stub_state()
s0 = out["streams"][0]
check("poll makes ZERO network artwork requests when uncached",
      rc == 0 and out["ok"] is True and len(st["image_requests"]) == 0,
      (rc, st["image_requests"]))
check("poll emits empty poster_url and valid poster_target when uncached",
      s0["poster_url"] == "" and s0["poster_target"] == {"item_id": "movie_png", "tag": "tag1"},
      (s0["poster_url"], s0["poster_target"]))

# Async artwork worker fetches, sanitizes, strips metadata, and caches.
rc_a, out_a = run_backend(LAN_CFG, "artwork", json.dumps({"endpoint": "lan", "targets": [s0["poster_target"]]}))
st_a = read_stub_state()
poster = out_a["posters"].get("movie_png:tag1", "")
check("artwork worker succeeds and returns local file:/// PNG URI",
      rc_a == 0 and out_a["ok"] is True and poster.startswith("file:///") and poster.endswith(".png") and out_a["failed"] == [],
      out_a)
local_path = uri_to_path(poster)
cached_bytes = open(local_path, "rb").read()
check("cached PNG inside state posters dir has tEXt metadata stripped",
      local_path.startswith(os.path.abspath(pdir) + os.sep)
      and b"SECRET_PNG_META" not in cached_bytes
      and b"tEXt" not in cached_bytes,
      local_path)
check("artwork request sent no Authorization header",
      len(st_a["image_requests"]) == 1 and st_a["image_requests"][0]["auth"] == "",
      st_a["image_requests"])

# Subsequent poll reads local cache without network I/O and emits poster_target: null.
rc2, out2 = run_backend(LAN_CFG)
st2 = read_stub_state()
check("subsequent poll serves cached poster with zero network artwork requests",
      rc2 == 0 and out2["streams"][0]["poster_url"] == poster
      and out2["streams"][0]["poster_target"] is None
      and len(st2["image_requests"]) == 1,
      (out2["streams"][0]["poster_url"], out2["streams"][0]["poster_target"], len(st2["image_requests"])))

# Changing the image tag busts the cache and emits a new poster_target.
set_sessions([{
    "Id": "sess1",
    "UserName": "viewer",
    "DeviceName": "Living Room",
    "Client": "Player",
    "PlayState": {"IsPaused": False, "PositionTicks": 0},
    "NowPlayingItem": {
        "Id": "movie_png",
        "Name": "Sample Film",
        "Type": "Movie",
        "ImageTags": {"Primary": "tag2"},
    },
}])
rc3, out3 = run_backend(LAN_CFG)
t3 = out3["streams"][0]["poster_target"]
rc3a, out3a = run_backend(LAN_CFG, "artwork", json.dumps([t3]))
poster2 = out3a["posters"].get("movie_png:tag2", "")
check("changed tag busts cache and fetches new local file",
      rc3 == 0 and out3["streams"][0]["poster_url"] == "" and t3 == {"item_id": "movie_png", "tag": "tag2"}
      and rc3a == 0 and poster2.startswith("file:///") and poster2 != poster and os.path.isfile(uri_to_path(poster2)),
      (t3, poster, poster2))

# Episode targets series JPEG poster and strips EXIF/COM metadata.
set_sessions([{
    "Id": "sess2",
    "UserName": "viewer",
    "DeviceName": "Bedroom",
    "Client": "Player",
    "PlayState": {"IsPaused": False, "PositionTicks": 0},
    "NowPlayingItem": {
        "Id": "ep_unused",
        "Name": "Pilot",
        "SeriesName": "Sample Series",
        "SeriesId": "series_jpg",
        "SeriesPrimaryImageTag": "sertag1",
        "Type": "Episode",
        "ParentIndexNumber": 1,
        "IndexNumber": 1,
        "ImageTags": {"Primary": "eptag1"},
    },
}])
rc4, out4 = run_backend(LAN_CFG)
ep_target = out4["streams"][0]["poster_target"]
rc4a, out4a = run_backend(LAN_CFG, "artwork", json.dumps({"endpoint": "lan", "targets": [ep_target]}))
ep_poster = out4a["posters"].get("series_jpg:sertag1", "")
ep_bytes = open(uri_to_path(ep_poster), "rb").read() if ep_poster else b""
st4 = read_stub_state()
check("episode artwork worker fetches series JPEG and strips EXIF/COM metadata",
      rc4 == 0 and ep_target == {"item_id": "series_jpg", "tag": "sertag1"}
      and rc4a == 0 and ep_poster.startswith("file:///") and ep_poster.endswith(".jpg")
      and b"SECRET_CAMERA_META" not in ep_bytes and b"SECRET_COMMENT_DATA" not in ep_bytes
      and st4["image_requests"][0]["item_id"] == "series_jpg",
      (ep_target, ep_poster))

# Public HTTPS failover works with artwork worker too.
clear_posters()
ep_file = os.path.join(os.environ["XDG_STATE_HOME"], "omarchy-jellyfin", "endpoint.json")
if os.path.exists(ep_file):
    os.unlink(ep_file)
rc5, out5 = run_backend(PUBLIC_CFG)
rc5a, out5a = run_backend(PUBLIC_CFG, "artwork", json.dumps({"endpoint": out5["endpoint"], "targets": [out5["streams"][0]["poster_target"]]}))
pub_poster = out5a["posters"].get("series_jpg:sertag1", "")
check("public HTTPS failover fetches and caches local poster via artwork worker",
      rc5 == 0 and out5["endpoint"] == "public" and rc5a == 0 and pub_poster.startswith("file:///"),
      (out5, out5a))
if os.path.exists(ep_file):
    os.unlink(ep_file)

print("byte limits and hostile artwork rejection:")
for item_id, label in [
    ("oversized_cl", "oversized response with Content-Length > 1 MiB"),
    ("oversized_stream", "oversized streamed response without Content-Length"),
    ("svg_disguised", "SVG disguised as image/png"),
    ("html_payload", "HTML error page"),
    ("truncated_png", "truncated PNG missing IEND"),
    ("bomb_png", "PNG decompression bomb (30000x30000)"),
    ("redir_poster", "302 redirect on artwork URL"),
]:
    clear_posters()
    set_sessions([])
    rc_h, out_h = run_backend(LAN_CFG, "artwork", json.dumps({"endpoint": "lan", "targets": [{"item_id": item_id, "tag": "t1"}]}))
    st_h = read_stub_state()
    files = os.listdir(pdir) if os.path.isdir(pdir) else []
    ok = rc_h == 0 and out_h["ok"] is True and out_h["posters"] == {} and f"{item_id}:t1" in out_h["failed"] and files == []
    if item_id == "redir_poster":
        ok = ok and st_h["caught"] == 0
    check(f"{label} is refused, marked failed, and never written to disk", ok, (out_h, files, st_h["caught"]))

print("strict image sanitization & metadata stripping:")
# PNG: ancillary metadata stripping & idempotence
png_meta = make_png(4, 4, extra_before=[(b"tEXt", b"Author\x00SECRET"), (b"eXIf", b"EXIFDATA")], extra_after=[(b"tIME", b"\x07\xe8\x01\x01\x00\x00\x00")])
san_png = jellyfin.sanitize_image(png_meta)
check("PNG strips all ancillary chunks and is idempotent",
      san_png is not None and san_png[0] == "png"
      and b"SECRET" not in san_png[1] and b"EXIFDATA" not in san_png[1] and b"tIME" not in san_png[1]
      and jellyfin.sanitize_image(san_png[1]) == san_png)

# PNG: IDAT zip bomb (small valid dims 4x4, zlib expands to 256 KiB)
png_zipbomb = make_png(4, 4, raw_override=b"\x00" * (256 * 1024))
check("PNG IDAT zip bomb rejected", jellyfin.sanitize_image(png_zipbomb) is None)

# PNG: bad CRC rejected
bad_crc_png = bytearray(san_png[1])
bad_crc_png[25] ^= 0xFF
check("PNG corrupt CRC rejected", jellyfin.sanitize_image(bytes(bad_crc_png)) is None)

# PNG: invalid (color_type, bit_depth) rejected
check("PNG invalid color_type/bit_depth (2, 4) rejected",
      jellyfin.sanitize_image(make_png(2, 2, color_type=2, bit_depth=4)) is None)

# PNG: APNG rejected
png_apng = make_png(2, 2, extra_before=[(b"acTL", struct.pack(">II", 2, 0))])
check("PNG APNG (acTL) rejected", jellyfin.sanitize_image(png_apng) is None)

# PNG: non-contiguous IDAT rejected
ihdr2 = struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0)
z2 = zlib.compress(b"\x00" * (2 * (1 + 6)))
non_contig = (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr2) + png_chunk(b"IDAT", z2[:4])
              + png_chunk(b"tEXt", b"a\x00b") + png_chunk(b"IDAT", z2[4:]) + png_chunk(b"IEND", b""))
check("PNG non-contiguous IDAT rejected", jellyfin.sanitize_image(non_contig) is None)

# PNG: trailing bytes after IEND rejected
check("PNG trailing bytes after IEND rejected", jellyfin.sanitize_image(san_png[1] + b"\x00") is None)

# PNG: Adam7 interlaced accepted
check("PNG Adam7 interlaced accepted",
      jellyfin.sanitize_image(make_png(13, 11, color_type=6, bit_depth=8, interlace=1)) is not None)

# PNG: indexed (color_type=3) with PLTE+tRNS accepted; without PLTE rejected
png_idx_ok = make_png(2, 2, color_type=3, bit_depth=8, plte=b"\xff\x00\x00\x00\xff\x00", trns=b"\x80\xff")
san_idx = jellyfin.sanitize_image(png_idx_ok)
check("PNG indexed with PLTE+tRNS accepted and keeps PLTE+tRNS",
      san_idx is not None and b"PLTE" in san_idx[1] and b"tRNS" in san_idx[1])
check("PNG indexed without PLTE rejected",
      jellyfin.sanitize_image(make_png(2, 2, color_type=3, bit_depth=8)) is None)

# PNG: bundled real asset sanitizes cleanly (bKGD stripped)
real_png = open(os.path.join(PLUGIN, "jellyfin.png"), "rb").read()
san_real = jellyfin.sanitize_image(real_png)
check("bundled jellyfin.png sanitizes cleanly with bKGD stripped",
      san_real is not None and san_real[0] == "png" and b"bKGD" not in san_real[1]
      and jellyfin.sanitize_image(san_real[1]) == san_real)

# JPEG: APP*/COM stripping, stuffing/restart handling, DNL/excess-SOS/trailing rejection
sof0 = struct.pack(">BHHB", 8, 120, 180, 3) + b"\x01\x11\x00\x02\x11\x00\x03\x11\x00"
sos3 = b"\x03\x01\x00\x02\x00\x03\x00\x00\x3f\x00"
jpg_with_meta = (
    b"\xff\xd8"
    + b"\xff\xe0" + struct.pack(">H", 16) + b"JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00"
    + b"\xff\xe1" + struct.pack(">H", 12) + b"Exif\x00\x00TEST"
    + b"\xff\xfe" + struct.pack(">H", 10) + b"COMMENT!"
    + b"\xff\xc0" + struct.pack(">H", len(sof0) + 2) + sof0
    + b"\xff\xda" + struct.pack(">H", len(sos3) + 2) + sos3
    + b"\xaa\xff\x00\xbb\xff\xd0\xcc"
    + b"\xff\xd9"
)
san_jpg = jellyfin.sanitize_image(jpg_with_meta)
check("JPEG strips APP0/APP1/COM and handles FF 00 stuffing + RST0",
      san_jpg is not None and san_jpg[0] == "jpg"
      and b"JFIF" not in san_jpg[1] and b"Exif" not in san_jpg[1] and b"COMMENT!" not in san_jpg[1]
      and jellyfin.sanitize_image(san_jpg[1]) == san_jpg)
check("JPEG trailing bytes after EOI rejected", jellyfin.sanitize_image(san_jpg[1] + b"\x00") is None)
jpg_dnl = san_jpg[1][:-2] + b"\xff\xdc\x00\x04\x00\x78\xff\xd9"
check("JPEG DNL marker rejected", jellyfin.sanitize_image(jpg_dnl) is None)
sof2 = struct.pack(">BHHB", 8, 120, 180, 1) + b"\x01\x11\x00"
sos1 = b"\x01\x01\x00\x00\x3f\x00"
one_scan = b"\xff\xda" + struct.pack(">H", len(sos1) + 2) + sos1 + b"\x11\x22"
jpg_prog_ok = b"\xff\xd8\xff\xc2" + struct.pack(">H", len(sof2) + 2) + sof2 + one_scan * 4 + b"\xff\xd9"
jpg_prog_many = b"\xff\xd8\xff\xc2" + struct.pack(">H", len(sof2) + 2) + sof2 + one_scan * 17 + b"\xff\xd9"
check("JPEG progressive with <=16 scans accepted", jellyfin.sanitize_image(jpg_prog_ok) is not None)
check("JPEG progressive with >16 scans rejected", jellyfin.sanitize_image(jpg_prog_many) is None)
sof0_bomb = struct.pack(">BHHB", 8, 3000, 3000, 1) + b"\x01\x11\x00"
jpg_bomb = b"\xff\xd8\xff\xc0" + struct.pack(">H", len(sof0_bomb) + 2) + sof0_bomb + one_scan + b"\xff\xd9"
check("JPEG >2048px rejected", jellyfin.sanitize_image(jpg_bomb) is None)

# WebP: VP8, VP8L, metadata stripping, animated rejection, trailing rejection
vp8_payload = bytes([0x10, 0x00, 0x00, 0x9d, 0x01, 0x2a]) + struct.pack("<HH", 120, 180)
valid_webp_vp8 = wrap_webp(webp_chunk(b"VP8 ", vp8_payload))
check("WebP VP8 accepted", jellyfin.sanitize_image(valid_webp_vp8) == ("webp", valid_webp_vp8))

bits = (119 & 0x3FFF) | ((179 & 0x3FFF) << 14)
vp8l_payload = b"\x2f" + struct.pack("<I", bits)
valid_webp_vp8l = wrap_webp(webp_chunk(b"VP8L", vp8l_payload))
check("WebP VP8L accepted", jellyfin.sanitize_image(valid_webp_vp8l) == ("webp", valid_webp_vp8l))

vp8x_meta_flags = bytes([0x08 | 0x04 | 0x20, 0, 0, 0]) + (119).to_bytes(3, "little") + (179).to_bytes(3, "little")
webp_with_meta = wrap_webp(
    webp_chunk(b"VP8X", vp8x_meta_flags)
    + webp_chunk(b"ICCP", b"ICC_PROFILE")
    + webp_chunk(b"VP8 ", vp8_payload)
    + webp_chunk(b"EXIF", b"EXIF_SECRET")
    + webp_chunk(b"XMP ", b"<xmp>SECRET</xmp>")
)
san_webp = jellyfin.sanitize_image(webp_with_meta)
check("WebP strips ICCP/EXIF/XMP and rebuilds clean RIFF",
      san_webp == ("webp", valid_webp_vp8)
      and b"EXIF_SECRET" not in san_webp[1] and b"ICC_PROFILE" not in san_webp[1])

vp8x_alpha = bytes([0x10 | 0x08, 0, 0, 0]) + (119).to_bytes(3, "little") + (179).to_bytes(3, "little")
webp_alpha = wrap_webp(
    webp_chunk(b"VP8X", vp8x_alpha)
    + webp_chunk(b"ALPH", b"\x00\x01\x02")
    + webp_chunk(b"VP8 ", vp8_payload)
    + webp_chunk(b"EXIF", b"EXIF_SECRET")
)
san_webp_alpha = jellyfin.sanitize_image(webp_alpha)
check("WebP VP8X+ALPH+VP8 strips EXIF and preserves alpha-only VP8X",
      san_webp_alpha is not None and b"EXIF_SECRET" not in san_webp_alpha[1]
      and b"ALPH" in san_webp_alpha[1] and jellyfin.sanitize_image(san_webp_alpha[1]) == san_webp_alpha)

vp8x_anim = bytes([0x02, 0, 0, 0]) + (119).to_bytes(3, "little") + (179).to_bytes(3, "little")
check("WebP animated (VP8X anim bit) rejected",
      jellyfin.sanitize_image(wrap_webp(webp_chunk(b"VP8X", vp8x_anim) + webp_chunk(b"VP8 ", vp8_payload))) is None)
check("WebP ANIM chunk rejected",
      jellyfin.sanitize_image(wrap_webp(webp_chunk(b"VP8 ", vp8_payload) + webp_chunk(b"ANIM", b"\x00" * 6))) is None)
check("WebP trailing bytes rejected", jellyfin.sanitize_image(valid_webp_vp8 + b"\x00") is None)
check("WebP VP8X without bitstream rejected",
      jellyfin.sanitize_image(wrap_webp(webp_chunk(b"VP8X", vp8x_meta_flags))) is None)

# GIF: extension stripping, GCE preservation, multi-frame & trailing rejection
gif_hdr = b"GIF89a" + struct.pack("<HH", 1, 1) + b"\x80\x00\x00\x00\x00\x00\xff\xff\xff"
gif_gce = b"\x21\xf9\x04\x00\x00\x00\x00\x00"
gif_com = b"\x21\xfe\x06SECRET\x00"
gif_app = b"\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00"
gif_frame = b"\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00"
gif_meta = gif_hdr + gif_com + gif_app + gif_gce + gif_frame + b"\x3b"
san_gif = jellyfin.sanitize_image(gif_meta)
check("GIF strips Comment/App extensions and preserves single GCE",
      san_gif == ("gif", gif_hdr + gif_gce + gif_frame + b"\x3b")
      and b"SECRET" not in san_gif[1] and b"NETSCAPE" not in san_gif[1]
      and jellyfin.sanitize_image(san_gif[1]) == san_gif)
check("GIF multi-frame rejected",
      jellyfin.sanitize_image(gif_hdr + gif_frame + gif_frame + b"\x3b") is None)
check("GIF trailing bytes rejected",
      jellyfin.sanitize_image(san_gif[1] + b"\x00") is None)
bad_lzw_frame = gif_frame[:10] + b"\x09" + gif_frame[11:]
check("GIF invalid LZW min code size rejected",
      jellyfin.sanitize_image(gif_hdr + bad_lzw_frame + b"\x3b") is None)

print("transport boundary and identifier safety:")
clear_posters()
check("public literal IP over http:// refused for artwork",
      jellyfin.fetch_poster("lan", "http://203.0.113.10:8095", "movie_png", "tag1") is None)
check("RFC 1918 IP over http:// refused for artwork",
      jellyfin.fetch_poster("lan", "http://10.20.30.40:8095", "movie_png", "tag1") is None)
check("plain http:// on public endpoint refused for artwork",
      jellyfin.fetch_poster("public", f"http://127.0.0.1:{PORT}", "movie_png", "tag1") is None)
check("path traversal in item_id refused",
      jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "../Sessions", "tag1") is None)
check("query injection in tag refused",
      jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "movie_png", "tag1&api_key=x") is None)

orig_gai = socket.getaddrinfo
socket.getaddrinfo = lambda h, p, *a, **kw: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("10.20.30.40", PORT))]
try:
    check("DNS resolving to RFC 1918 IP refused for artwork",
          jellyfin.fetch_poster("lan", f"http://box.local:{PORT}", "movie_png", "tag1") is None)
finally:
    socket.getaddrinfo = orig_gai

print("poster cache filesystem safety, legacy eviction, and pruning:")
clear_posters()
target_dir = os.path.join(WORK, "symlink_target")
os.makedirs(target_dir, exist_ok=True)
state_dir = os.path.join(os.environ["XDG_STATE_HOME"], "omarchy-jellyfin")
os.makedirs(state_dir, mode=0o700, exist_ok=True)
os.symlink(target_dir, pdir)
res_symdir = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "movie_png", "tag1")
check("symlinked posters directory is refused",
      res_symdir is None and os.listdir(target_dir) == [],
      (res_symdir, os.listdir(target_dir)))
os.unlink(pdir)

os.makedirs(pdir, mode=0o777, exist_ok=True)
os.chmod(pdir, 0o777)
res_ww = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "movie_png", "tag1")
check("world-writable posters directory is refused",
      res_ww is None and os.listdir(pdir) == [],
      (res_ww, os.listdir(pdir)))
os.chmod(pdir, 0o700)

victim = os.path.join(WORK, "victim_file")
with open(victim, "wb") as f:
    f.write(b"untouched-victim")
key = hashlib.sha256(b"movie_png\x00tag1\x00180").hexdigest()[:32]
os.symlink(victim, os.path.join(pdir, f"{key}.png"))
res_symfile = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "movie_png", "tag1")
check("planted symlink at cache file is replaced atomically without touching victim",
      isinstance(res_symfile, str) and res_symfile.startswith("file:///")
      and open(victim, "rb").read() == b"untouched-victim"
      and not os.path.islink(os.path.join(pdir, f"{key}.png")))

# Legacy unstripped PNG sitting in cache is evicted on lookup_cached_poster.
legacy_path = os.path.join(pdir, f"{key}.png")
with open(legacy_path, "wb") as f:
    f.write(png_meta)
check("legacy unstripped cache file is evicted on lookup",
      jellyfin.lookup_cached_poster("movie_png", "tag1") is None and not os.path.exists(legacy_path))

# Sibling extension is removed and stale .tmp (>60s) is pruned on write.
sib_path = os.path.join(pdir, f"{key}.jpg")
stale_tmp = os.path.join(pdir, ".stale.1234.tmp")
with open(sib_path, "wb") as f:
    f.write(b"old")
with open(stale_tmp, "wb") as f:
    f.write(b"tmp")
os.utime(stale_tmp, (time.time() - 120, time.time() - 120))
res_sib = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "movie_png", "tag1")
check("sibling extension removed and stale .tmp (>60s) pruned on write",
      res_sib is not None and not os.path.exists(sib_path) and not os.path.exists(stale_tmp))

clear_posters()
os.makedirs(pdir, mode=0o700, exist_ok=True)
for i in range(jellyfin.MAX_CACHED_POSTERS + 10):
    fp = os.path.join(pdir, f"old_{i:03d}.png")
    with open(fp, "wb") as f:
        f.write(b"x")
    os.utime(fp, (1000 + i, 1000 + i))
res_prune = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "movie_png", "tag1")
remaining = [n for n in os.listdir(pdir) if not n.startswith(".")]
check("cache pruning caps posters dir at MAX_CACHED_POSTERS",
      res_prune is not None and len(remaining) == jellyfin.MAX_CACHED_POSTERS
      and os.path.basename(uri_to_path(res_prune)) in remaining,
      len(remaining))

print("artwork batch count cap, deduplication, and wall-clock deadlines:")
# 1. Batch of 8 uncached targets caps network fetches at 4 without negative-caching deferred targets.
clear_posters()
set_sessions([])
targets8 = [{"item_id": f"bulk_{i}", "tag": "t1"} for i in range(8)]
rc_b1, out_b1 = run_backend(LAN_CFG, "artwork", json.dumps({"endpoint": "lan", "targets": targets8}))
st_b1 = read_stub_state()
check("artwork batch caps network fetches at MAX_ARTWORK_FETCHES_PER_POLL and does not fail deferred targets",
      rc_b1 == 0 and out_b1["ok"] is True
      and len(st_b1["image_requests"]) == jellyfin.MAX_ARTWORK_FETCHES_PER_POLL
      and len(out_b1["posters"]) == jellyfin.MAX_ARTWORK_FETCHES_PER_POLL
      and out_b1["failed"] == [],
      (len(st_b1["image_requests"]), out_b1))

# Second batch fills remaining 4 using disk hits for the first 4.
rc_b2, out_b2 = run_backend(LAN_CFG, "artwork", json.dumps({"endpoint": "lan", "targets": targets8}))
st_b2 = read_stub_state()
check("second artwork batch caches remaining 4 using disk hits for first 4",
      rc_b2 == 0 and len(st_b2["image_requests"]) == 8 and len(out_b2["posters"]) == 8,
      (len(st_b2["image_requests"]), len(out_b2["posters"])))

# 2. Deduplication + cached hit after cap.
clear_posters()
pre_cached = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "bulk_cached", "t1")
set_sessions([])
targets_dup = [
    {"item_id": "bulk_dup", "tag": "t1"},
    {"item_id": "bulk_dup", "tag": "t1"},
    {"item_id": "bulk_u1", "tag": "t1"},
    {"item_id": "bulk_u2", "tag": "t1"},
    {"item_id": "bulk_u3", "tag": "t1"},
    {"item_id": "bulk_u4", "tag": "t1"},
    {"item_id": "bulk_cached", "tag": "t1"},
]
rc_d, out_d = run_backend(LAN_CFG, "artwork", json.dumps({"endpoint": "lan", "targets": targets_dup}))
st_d = read_stub_state()
check("artwork batch deduplicates targets and serves cached hit even past fetch cap",
      rc_d == 0 and len(st_d["image_requests"]) == jellyfin.MAX_ARTWORK_FETCHES_PER_POLL
      and out_d["posters"].get("bulk_cached:t1") == pre_cached
      and "bulk_u4:t1" not in out_d["posters"]
      and "bulk_u4:t1" not in out_d["failed"],
      (len(st_d["image_requests"]), out_d))

# 3. Slow-drip HTTP/HTTPS/slowloris abort at wall-clock deadline.
clear_posters()
t0 = time.monotonic()
with jellyfin.PosterBudget(max_fetches=4, budget_sec=0.5) as b_http:
    res_slow_http = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "slow_body", "t1", budget=b_http)
dt_http = time.monotonic() - t0
check("slow-drip HTTP artwork body aborts at wall-clock deadline",
      res_slow_http is None and dt_http < 1.2,
      (res_slow_http, round(dt_http, 3)))

t0 = time.monotonic()
with jellyfin.PosterBudget(max_fetches=4, budget_sec=0.5) as b_https:
    res_slow_https = jellyfin.fetch_poster("public", f"https://127.0.0.1:{TLS_PORT}", "slow_body", "t1", budget=b_https)
dt_https = time.monotonic() - t0
check("slow-drip HTTPS artwork body aborts at wall-clock deadline",
      res_slow_https is None and dt_https < 1.2,
      (res_slow_https, round(dt_https, 3)))

t0 = time.monotonic()
with jellyfin.PosterBudget(max_fetches=4, budget_sec=0.5) as b_hdr:
    res_slow_hdr = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "slow_headers", "t1", budget=b_hdr)
dt_hdr = time.monotonic() - t0
check("slowloris HTTP header trickle aborts at wall-clock deadline",
      res_slow_hdr is None and dt_hdr < 1.2,
      (res_slow_hdr, round(dt_hdr, 3)))

# 4. Artwork batch with hanging posters returns within total budget and returns cached posters.
clear_posters()
cached_hang = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "bulk_cached_ok", "t1")
set_sessions([])
hang_targets = [{"item_id": f"hang_{i}", "tag": "t1"} for i in range(5)] + [{"item_id": "bulk_cached_ok", "tag": "t1"}]
t0 = time.monotonic()
rc_hang, out_hang = run_backend(LAN_CFG, "artwork", json.dumps({"endpoint": "lan", "targets": hang_targets}))
dt_hang = time.monotonic() - t0
check("artwork batch with hanging posters finishes within budget and serves cached posters",
      rc_hang == 0 and out_hang["ok"] is True
      and dt_hang < jellyfin.ARTWORK_POLL_BUDGET_SEC + 1.5
      and out_hang["posters"].get("bulk_cached_ok:t1") == cached_hang
      and "hang_0:t1" in out_hang["failed"],
      (round(dt_hang, 3), out_hang))

print("QML guards and watchdog consistency:")
panel_src = open(os.path.join(PLUGIN, "Panel.qml"), encoding="utf-8").read()
svc_src = open(os.path.join(PLUGIN, "JellyfinService.qml"), encoding="utf-8").read()
ready_src = open(os.path.join(PLUGIN, "Readiness.js"), encoding="utf-8").read()

check("Panel.qml gates poster Image.source with strict hashed file:/// regex and traversal rejection",
      "[0-9a-f]{32}\\.(png|jpg|webp|gif)$" in panel_src
      and "%2e|%2f|%5c" in panel_src
      and "source: modelData.poster_url" not in panel_src)
check("Panel.qml sets both sourceSize.width and sourceSize.height and elide on user line",
      "sourceSize.width:" in panel_src and "sourceSize.height:" in panel_src and "elide: Text.ElideRight" in panel_src)
check("Panel.qml gates Qt.openUrlExternally on safeWebUrl",
      "Qt.openUrlExternally(titleText.safeUrl)" in panel_src and "/^https?:\\/\\/" in panel_src)
check("no QML file embeds a literal http:// or https:// URL",
      all("http://" not in open(p, encoding="utf-8").read() and "https://" not in open(p, encoding="utf-8").read()
          for p in pathlib.Path(PLUGIN).glob("*.qml")))

m_wd = re.search(r"id:\s*pollWatchdog\b[\s\S]*?interval:\s*(\d+)", svc_src)
m_ov = re.search(r"MAX_POLL_OVERRUN_MS\s*=\s*(\d+)", ready_src)
check("JellyfinService.qml defines pollWatchdog, actionWatchdog, artworkWatchdog and negative-cache cooldown",
      "id: pollWatchdog" in svc_src and "id: actionWatchdog" in svc_src
      and "id: artworkWatchdog" in svc_src and "artworkFailedUntil" in svc_src)
check("Readiness.js MAX_POLL_OVERRUN_MS exceeds pollWatchdog interval",
      m_wd is not None and m_ov is not None and int(m_ov.group(1)) > int(m_wd.group(1)),
      (m_wd.group(1) if m_wd else None, m_ov.group(1) if m_ov else None))

print()
print(f"poster fetch: {PASS} passed, {FAIL} failed")
sys.exit(0 if FAIL == 0 else 1)
PY
