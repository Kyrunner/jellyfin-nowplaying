#!/usr/bin/env bash
# Byte-limited artwork fetching, image validation, safe caching, and QML guard.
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


def make_png(w=2, h=3, color=(20, 40, 80)):
    def chunk(ctype, body):
        crc = zlib.crc32(ctype + body) & 0xFFFFFFFF
        return struct.pack(">I", len(body)) + ctype + body + struct.pack(">I", crc)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + bytes(color) * w for _ in range(h))
    idat = zlib.compress(raw)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def make_jpeg(w=120, h=180):
    # Minimal structurally valid baseline JPEG with SOF0, SOS, and EOI.
    sof0 = struct.pack(">BHHB", 8, h, w, 1) + b"\x01\x11\x00"
    sos = b"\x01\x01\x00\x00\x3f\x00"
    return (
        b"\xff\xd8"
        + b"\xff\xc0" + struct.pack(">H", len(sof0) + 2) + sof0
        + b"\xff\xda" + struct.pack(">H", len(sos) + 2) + sos
        + b"\x00\x00"
        + b"\xff\xd9"
    )


def make_png_bomb(w=30000, h=30000):
    def chunk(ctype, body):
        crc = zlib.crc32(ctype + body) & 0xFFFFFFFF
        return struct.pack(">I", len(body)) + ctype + body + struct.pack(">I", crc)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", b"\x78\x9c\x03\x00\x00\x00\x00\x01") + chunk(b"IEND", b"")


VALID_PNG = make_png(2, 3, (10, 20, 30))
VALID_PNG_2 = make_png(2, 3, (90, 80, 70))
VALID_JPG = make_jpeg(120, 180)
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
                # Trickles 1 byte every 50ms: resets naive per-read socket timeouts
                # forever unless a total wall-clock deadline is enforced.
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
                # Slowloris header trickle: sends one header line every 50ms.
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
                # Accepts connection and trickles slowly for 10s.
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
                # Advertises > 1 MiB Content-Length and tries to send it.
                body = VALID_PNG + (b"x" * (1200 * 1024))
                self._send_bytes(200, "image/png", body)
            elif item_id == "oversized_stream":
                # Streams > 1 MiB without Content-Length (Connection: close).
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
import json, os, pathlib, shutil, socket, struct, subprocess, sys, time, urllib.parse, urllib.request, zlib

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


def run_backend(cfg):
    cfg_path = os.path.join(WORK, "config.json")
    with open(cfg_path, "w") as f:
        json.dump(cfg, f)
    env = os.environ.copy()
    env["OMARCHY_JELLYFIN_CONFIG"] = cfg_path
    proc = subprocess.run(
        ["bash", os.path.join(PLUGIN, "backend.sh")],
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


LAN_CFG = {"url": f"http://127.0.0.1:{PORT}", "token": TOKEN}
PUBLIC_CFG = {"url": "http://127.0.0.1:1", "token": TOKEN, "public_url": f"https://127.0.0.1:{TLS_PORT}"}

print("end-to-end local artwork fetch and caching:")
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
poster = out["streams"][0]["poster_url"]
check("poll succeeds with valid PNG poster", rc == 0 and out["ok"] is True, out)
check("poster_url is a local file:/// URI", isinstance(poster, str) and poster.startswith("file:///"), poster)
local_path = uri_to_path(poster)
check("local poster is a .png inside state posters dir",
      local_path.startswith(os.path.abspath(pdir) + os.sep) and local_path.endswith(".png") and os.path.isfile(local_path),
      local_path)
check("artwork request sent no Authorization header",
      len(st["image_requests"]) == 1 and st["image_requests"][0]["auth"] == "",
      st["image_requests"])

# Second poll hits cache without contacting stub for the image again.
rc2, out2 = run_backend(LAN_CFG)
st2 = read_stub_state()
check("second poll reuses cached poster without re-fetching",
      rc2 == 0 and out2["streams"][0]["poster_url"] == poster and len(st2["image_requests"]) == 1,
      (out2["streams"][0]["poster_url"], len(st2["image_requests"])))

# Changing the image tag busts the cache and writes a new file.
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
poster2 = out3["streams"][0]["poster_url"]
check("changed tag busts cache and fetches new local file",
      rc3 == 0 and isinstance(poster2, str) and poster2.startswith("file:///") and poster2 != poster and os.path.isfile(uri_to_path(poster2)),
      (poster, poster2))

# Episode uses series poster (JPEG) rather than episode still.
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
ep_poster = out4["streams"][0]["poster_url"]
st4 = read_stub_state()
check("episode fetches series JPEG poster locally",
      rc4 == 0 and isinstance(ep_poster, str) and ep_poster.startswith("file:///") and ep_poster.endswith(".jpg")
      and st4["image_requests"][0]["item_id"] == "series_jpg",
      (ep_poster, st4["image_requests"]))

# Public HTTPS failover fetches artwork over HTTPS too.
clear_posters()
ep_file = os.path.join(os.environ["XDG_STATE_HOME"], "omarchy-jellyfin", "endpoint.json")
if os.path.exists(ep_file):
    os.unlink(ep_file)
rc5, out5 = run_backend(PUBLIC_CFG)
pub_poster = out5["streams"][0]["poster_url"]
check("public HTTPS failover fetches and caches local poster",
      rc5 == 0 and out5["endpoint"] == "public" and isinstance(pub_poster, str) and pub_poster.startswith("file:///"),
      out5)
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
    set_sessions([{
        "Id": "s",
        "UserName": "viewer",
        "DeviceName": "Box",
        "Client": "Player",
        "PlayState": {},
        "NowPlayingItem": {
            "Id": item_id,
            "Name": "Hostile",
            "Type": "Movie",
            "ImageTags": {"Primary": "t1"},
        },
    }])
    rc_h, out_h = run_backend(LAN_CFG)
    st_h = read_stub_state()
    files = os.listdir(pdir) if os.path.isdir(pdir) else []
    ok = rc_h == 0 and out_h["ok"] is True and out_h["streams"][0]["poster_url"] is None and files == []
    if item_id == "redir_poster":
        ok = ok and st_h["caught"] == 0
    check(f"{label} is refused without writing to disk", ok, (out_h["streams"][0]["poster_url"], files, st_h["caught"]))

print("image validator format coverage:")
# Minimal valid GIF89a (1x1)
valid_gif = b"GIF89a" + struct.pack("<HH", 1, 1) + b"\x80\x00\x00\x00\x00\x00\xff\xff\xff\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b"
check("valid GIF89a accepted", jellyfin.validate_image(valid_gif) == "gif")
# Minimal valid WebP VP8 (lossy)
vp8_payload = bytes([0x10, 0x00, 0x00, 0x9d, 0x01, 0x2a]) + struct.pack("<HH", 120, 180)
valid_webp_vp8 = b"RIFF" + struct.pack("<I", 12 + len(vp8_payload)) + b"WEBP" + b"VP8 " + struct.pack("<I", len(vp8_payload)) + vp8_payload
check("valid WebP VP8 accepted", jellyfin.validate_image(valid_webp_vp8) == "webp")
# Minimal valid WebP VP8L (lossless)
bits = (119 & 0x3FFF) | ((179 & 0x3FFF) << 14)
vp8l_payload = b"\x2f" + struct.pack("<I", bits)
valid_webp_vp8l = b"RIFF" + struct.pack("<I", 12 + len(vp8l_payload)) + b"WEBP" + b"VP8L" + struct.pack("<I", len(vp8l_payload)) + vp8l_payload
check("valid WebP VP8L accepted", jellyfin.validate_image(valid_webp_vp8l) == "webp")
# Minimal valid WebP VP8X (extended)
vp8x_payload = b"\x00\x00\x00\x00" + (119).to_bytes(3, "little") + (179).to_bytes(3, "little")
valid_webp_vp8x = b"RIFF" + struct.pack("<I", 12 + len(vp8x_payload)) + b"WEBP" + b"VP8X" + struct.pack("<I", len(vp8x_payload)) + vp8x_payload
check("valid WebP VP8X accepted", jellyfin.validate_image(valid_webp_vp8x) == "webp")
# JPEG decompression bomb (30000x30000 in SOF0)
sof0_bomb = struct.pack(">BHHB", 8, 30000, 30000, 1) + b"\x01\x11\x00"
sos = b"\x01\x01\x00\x00\x3f\x00"
jpeg_bomb = b"\xff\xd8\xff\xc0" + struct.pack(">H", len(sof0_bomb) + 2) + sof0_bomb + b"\xff\xda" + struct.pack(">H", len(sos) + 2) + sos + b"\x00\xff\xd9"
check("JPEG decompression bomb rejected", jellyfin.validate_image(jpeg_bomb) is None)
# Truncated JPEG (no EOI)
check("truncated JPEG rejected", jellyfin.validate_image(jpeg_bomb[:-2]) is None)
# Bundled real PNG validates cleanly
check("real PNG asset validates", jellyfin.validate_image(open(os.path.join(PLUGIN, "jellyfin.png"), "rb").read()) == "png")

print("transport boundary and identifier safety:")
clear_posters()
check("public literal IP over http:// refused for artwork",
      jellyfin.fetch_poster("lan", "http://203.0.113.10:8095", "movie_png", "tag1") is None)
check("plain http:// on public endpoint refused for artwork",
      jellyfin.fetch_poster("public", f"http://127.0.0.1:{PORT}", "movie_png", "tag1") is None)
check("path traversal in item_id refused",
      jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "../Sessions", "tag1") is None)
check("query injection in tag refused",
      jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "movie_png", "tag1&api_key=x") is None)

orig_gai = socket.getaddrinfo
socket.getaddrinfo = lambda h, p, *a, **kw: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("203.0.113.5", PORT))]
try:
    check("DNS resolving to public IP refused for artwork",
          jellyfin.fetch_poster("lan", f"http://evil.local:{PORT}", "movie_png", "tag1") is None)
finally:
    socket.getaddrinfo = orig_gai

print("poster cache filesystem safety and pruning:")
# Symlinked posters dir refused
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

# World-writable posters dir refused
os.makedirs(pdir, mode=0o777, exist_ok=True)
os.chmod(pdir, 0o777)
res_ww = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "movie_png", "tag1")
check("world-writable posters directory is refused",
      res_ww is None and os.listdir(pdir) == [],
      (res_ww, os.listdir(pdir)))
os.chmod(pdir, 0o700)

# Planted symlink at exact cache filename is never read through or followed on write
import hashlib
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

# No leftover temp files
check("no temp files left in posters dir",
      [n for n in os.listdir(pdir) if ".tmp" in n] == [])

# Cache pruning bounds files to MAX_CACHED_POSTERS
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

print("artwork fetch count cap, deduplication, and wall-clock deadlines:")
def make_session(idx, item_id, tag="t1"):
    return {
        "Id": f"sess_{idx}",
        "UserName": "viewer",
        "DeviceName": f"Device {idx}",
        "Client": "Player",
        "SupportsRemoteControl": True,
        "SupportsMediaControl": True,
        "PlayState": {"IsPaused": False, "PositionTicks": 0, "CanSeek": True},
        "NowPlayingItem": {
            "Id": item_id,
            "Name": f"Item {idx}",
            "Type": "Movie",
            "RunTimeTicks": 36000000000,
            "ImageTags": {"Primary": tag},
        },
    }

# 1. Per-poll uncached fetch cap (MAX_ARTWORK_FETCHES_PER_POLL = 4) across 8 streams.
clear_posters()
set_sessions([make_session(i, f"bulk_{i}", "t1") for i in range(8)])
rc_b1, out_b1 = run_backend(LAN_CFG)
st_b1 = read_stub_state()
posters_b1 = [s["poster_url"] for s in out_b1["streams"]]
check("poll with 8 uncached streams publishes all 8 streams and caps network fetches",
      rc_b1 == 0 and out_b1["ok"] is True
      and len(out_b1["streams"]) == 8
      and len(st_b1["image_requests"]) == jellyfin.MAX_ARTWORK_FETCHES_PER_POLL
      and sum(1 for p in posters_b1 if isinstance(p, str) and p.startswith("file:///")) == jellyfin.MAX_ARTWORK_FETCHES_PER_POLL
      and sum(1 for p in posters_b1 if p is None) == 8 - jellyfin.MAX_ARTWORK_FETCHES_PER_POLL,
      (len(st_b1["image_requests"]), posters_b1))

# Second poll fills the remaining 4 without re-fetching the first 4.
rc_b2, out_b2 = run_backend(LAN_CFG)
st_b2 = read_stub_state()
posters_b2 = [s["poster_url"] for s in out_b2["streams"]]
check("second poll caches remaining 4 streams using disk hits for the first 4",
      rc_b2 == 0 and out_b2["ok"] is True
      and len(st_b2["image_requests"]) == 8
      and all(isinstance(p, str) and p.startswith("file:///") for p in posters_b2),
      (len(st_b2["image_requests"]), posters_b2))

# 2. In-poll deduplication + cached poster served even after uncached cap is reached.
clear_posters()
pre_cached = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "bulk_cached", "t1")
set_sessions([
    make_session(0, "bulk_dup", "t1"),
    make_session(1, "bulk_dup", "t1"),  # duplicate of stream 0
    make_session(2, "bulk_u1", "t1"),
    make_session(3, "bulk_u2", "t1"),
    make_session(4, "bulk_u3", "t1"),   # 4th unique uncached fetch
    make_session(5, "bulk_u4", "t1"),   # 5th unique uncached -> deferred
    make_session(6, "bulk_cached", "t1"),  # already on disk -> still served
])
rc_d, out_d = run_backend(LAN_CFG)
st_d = read_stub_state()
pd = [s["poster_url"] for s in out_d["streams"]]
check("in-poll deduplication avoids duplicate fetches and shares local URI",
      rc_d == 0 and pd[0] is not None and pd[0] == pd[1]
      and len(st_d["image_requests"]) == jellyfin.MAX_ARTWORK_FETCHES_PER_POLL,
      (len(st_d["image_requests"]), pd[:2]))
check("cached poster after fetch cap still resolves while excess uncached is deferred",
      pd[5] is None and pd[6] == pre_cached,
      (pd[5], pd[6], pre_cached))

# 3. Slow-drip body aborts at wall-clock deadline (HTTP and HTTPS).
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

# 4. Slowloris header trickle aborts at wall-clock deadline.
t0 = time.monotonic()
with jellyfin.PosterBudget(max_fetches=4, budget_sec=0.5) as b_hdr:
    res_slow_hdr = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "slow_headers", "t1", budget=b_hdr)
dt_hdr = time.monotonic() - t0
check("slowloris HTTP header trickle aborts at wall-clock deadline",
      res_slow_hdr is None and dt_hdr < 1.2,
      (res_slow_hdr, round(dt_hdr, 3)))

# 5. End-to-end poll with multiple hanging posters publishes status within total deadline
#    while still returning cached posters.
clear_posters()
cached_hang = jellyfin.fetch_poster("lan", f"http://127.0.0.1:{PORT}", "bulk_cached_ok", "t1")
set_sessions([
    make_session(0, "hang_0", "t1"),
    make_session(1, "hang_1", "t1"),
    make_session(2, "hang_2", "t1"),
    make_session(3, "hang_3", "t1"),
    make_session(4, "hang_4", "t1"),
    make_session(5, "bulk_cached_ok", "t1"),
])
t0 = time.monotonic()
rc_hang, out_hang = run_backend(LAN_CFG)
dt_hang = time.monotonic() - t0
st_hang = read_stub_state()
ph = [s["poster_url"] for s in out_hang["streams"]]
check("end-to-end poll with 5 slow/hanging posters publishes all streams within total budget",
      rc_hang == 0 and out_hang["ok"] is True
      and len(out_hang["streams"]) == 6
      and dt_hang < jellyfin.ARTWORK_POLL_BUDGET_SEC + 1.5
      and all(p is None for p in ph[:5])
      and ph[5] == cached_hang
      and len(st_hang["image_requests"]) <= jellyfin.MAX_ARTWORK_FETCHES_PER_POLL,
      (round(dt_hang, 3), len(st_hang["image_requests"]), ph))

# 6. One hanging poster times out at per-request cap, leaving room for a fast poster in the same poll.
clear_posters()
set_sessions([
    make_session(0, "hang_one", "t1"),
    make_session(1, "movie_png", "t1"),
])
t0 = time.monotonic()
rc_mix, out_mix = run_backend(LAN_CFG)
dt_mix = time.monotonic() - t0
pm = [s["poster_url"] for s in out_mix["streams"]]
check("hanging first poster leaves remaining poll budget for a fast second poster",
      rc_mix == 0 and out_mix["ok"] is True
      and pm[0] is None
      and isinstance(pm[1], str) and pm[1].startswith("file:///")
      and dt_mix < jellyfin.ARTWORK_POLL_BUDGET_SEC + 1.5,
      (round(dt_mix, 3), pm))

print("QML local-only Image source guard:")
panel_src = open(os.path.join(PLUGIN, "Panel.qml"), encoding="utf-8").read()
check("Panel.qml gates poster source on file:///",
      'startsWith("file:///")' in panel_src and 'source: modelData.poster_url' not in panel_src)
check("no QML file embeds an http(s):// image source",
      all("http://" not in open(p, encoding="utf-8").read() and "https://" not in open(p, encoding="utf-8").read()
          for p in pathlib.Path(PLUGIN).glob("*.qml")))

print()
print(f"poster fetch: {PASS} passed, {FAIL} failed")
sys.exit(0 if FAIL == 0 else 1)
PY
