#!/usr/bin/env bash
# Config parsing, credential handling, loopback-only plain HTTP, DNS/TLS
# deadlines, non-recursive failover, control.py & flatten.py hardening.
#
#   bash backend-config.test.sh
#
# Runs against local stubs on 127.0.0.1, so it needs no real server and no
# credentials.
set -u

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'kill ${STUB_PID:-} 2>/dev/null; rm -rf "$WORK"' EXIT
export XDG_STATE_HOME="$WORK/state"   # keep the endpoint memory out of the real one

PORT="${JELLYFIN_TEST_PORT:-8792}"
GOOD_TOKEN="realtoken-abcdef0123456789"
export STUB_TOKEN="$GOOD_TOKEN" STUB_LOG="$WORK/seen-token.txt" STUB_PORT="$PORT"

# One plain stub, one TLS stub, a redirector, its target, an oversized responder,
# and a slow-TLS-handshake trap socket that accepts TCP and stalls forever.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=127.0.0.1" \
  -addext "subjectAltName=IP:127.0.0.1" -keyout "$WORK/key.pem" -out "$WORK/cert.pem" >/dev/null 2>&1
export SSL_CERT_FILE="$WORK/cert.pem" STUB_CERT="$WORK/cert.pem" STUB_CERTKEY="$WORK/key.pem"
TLS_PORT=$((PORT + 20)); REDIR_PORT=$((PORT + 21)); CATCH_PORT=$((PORT + 22)); BIG_PORT=$((PORT + 23)); STALL_TLS_PORT=$((PORT + 24))
export TLS_PORT REDIR_PORT CATCH_PORT BIG_PORT STALL_TLS_PORT CATCH_LOG="$WORK/caught-token.txt"

python3 - <<'PY' &
import http.server, json, os, re, socket, ssl, threading, time
TOKEN = os.environ["STUB_TOKEN"]; LOG = os.environ["STUB_LOG"]; CATCH_LOG = os.environ["CATCH_LOG"]


def token_of(h):
    m = re.search(r'Token="([^"]*)"', h.headers.get("Authorization", ""))
    return m.group(1) if m else ""


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        got = token_of(self)
        with open(LOG, "w") as f:
            f.write(got)
        body = b"[]"
        self.send_response(200 if got == TOKEN else 401)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        got = token_of(self)
        with open(LOG, "w") as f:
            f.write(got)
        self.send_response(204 if got == TOKEN else 401)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *a):
        pass


class Redirect(H):
    def _go(self):
        self.send_response(302)
        self.send_header("Location", "http://127.0.0.1:%s%s" % (os.environ["CATCH_PORT"], self.path))
        self.send_header("Content-Length", "0")
        self.end_headers()
    do_GET = do_POST = _go


class Catch(H):
    def _got(self):
        with open(CATCH_LOG, "w") as f:
            f.write(token_of(self))
        body = b"[]"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    do_GET = do_POST = _got


class Big(H):
    def do_GET(self):
        body = b'[{"pad": "' + b"x" * (5 * 1024 * 1024) + b'"}]'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass


def serve(port, handler, tls=False):
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", int(port)), handler)
    if tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(os.environ["STUB_CERT"], os.environ["STUB_CERTKEY"])
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    threading.Thread(target=srv.serve_forever, daemon=True).start()


def serve_stall_tls(port):
    ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("127.0.0.1", int(port)))
    ls.listen(8)
    def _loop():
        while True:
            try:
                conn, _ = ls.accept()
                threading.Thread(target=lambda c: (time.sleep(10), c.close()), args=(conn,), daemon=True).start()
            except OSError:
                break
    threading.Thread(target=_loop, daemon=True).start()


serve(os.environ["STUB_PORT"], H)
serve(os.environ["TLS_PORT"], H, tls=True)
serve(os.environ["REDIR_PORT"], Redirect)
serve(os.environ["CATCH_PORT"], Catch)
serve(os.environ["BIG_PORT"], Big)
serve_stall_tls(os.environ["STALL_TLS_PORT"])
threading.Event().wait()
PY
STUB_PID=$!

for p in "$PORT" "$TLS_PORT" "$REDIR_PORT" "$CATCH_PORT" "$BIG_PORT" "$STALL_TLS_PORT"; do
  for _ in $(seq 30); do
    (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && break
    read -r -t 0.1 < /dev/zero 2>/dev/null || true
  done
done

pass=0
fail=0

run() { # name, expected-substring, config-json ("" means no config file at all), [backend args...]
  local name="$1" want="$2" cfg="$3" out
  shift 3
  rm -f "$WORK/seen-token.txt"
  if [ -z "$cfg" ]; then rm -f "$WORK/config.json"; else printf '%s' "$cfg" >"$WORK/config.json"; fi
  out=$(OMARCHY_JELLYFIN_CONFIG="$WORK/config.json" "$PLUGIN/backend.sh" "$@" 2>&1)
  if [[ "$out" == *"$want"* ]]; then
    pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else
    fail=$((fail + 1)); printf '  FAIL  %s\n        want %s\n        got  %s\n' "$name" "$want" "$out"
  fi
}

U="http://127.0.0.1:$PORT"
UT="https://127.0.0.1:$TLS_PORT"
UR="http://127.0.0.1:$REDIR_PORT"
UB="http://127.0.0.1:$BIG_PORT"
USTALL="https://127.0.0.1:$STALL_TLS_PORT"

echo "config errors are reported as config errors:"
run "missing file"          '"error":"not configured"' ""
run "unparseable JSON"      '"error":"bad config"'     '{"url": '
run "not a JSON object"     '"error":"bad config"'     '["url","token"]'
run "token absent"          '"error":"bad config"'     "{\"url\":\"$U\",\"web_base\":\"https://web.example\"}"
run "token empty"           '"error":"bad config"'     "{\"url\":\"$U\",\"token\":\"\",\"web_base\":\"https://web.example\"}"
run "token null"            '"error":"bad config"'     "{\"url\":\"$U\",\"token\":null,\"web_base\":\"https://web.example\"}"
run "url absent"            '"error":"bad config"'     "{\"token\":\"$GOOD_TOKEN\"}"
run "url empty"             '"error":"bad config"'     "{\"url\":\"\",\"token\":\"$GOOD_TOKEN\"}"
run "non-string url"        '"error":"bad config"'     "{\"url\":12345,\"token\":\"$GOOD_TOKEN\"}"
run "non-string token"      '"error":"bad config"'     "{\"url\":\"$U\",\"token\":[\"abc\"]}"
run "quote in token"        '"error":"bad config"'     "{\"url\":\"$U\",\"token\":\"bad\\\"quote\"}"
run "control char in token" '"error":"bad config"'     "{\"url\":\"$U\",\"token\":\"abc\\ndef\"}"
run "userinfo in url"       '"error":"bad config"'     "{\"url\":\"https://user:pass@127.0.0.1:$TLS_PORT\",\"token\":\"$GOOD_TOKEN\"}"
run "query in url"          '"error":"bad config"'     "{\"url\":\"$UT?foo=1\",\"token\":\"$GOOD_TOKEN\"}"
run "fragment in url"       '"error":"bad config"'     "{\"url\":\"$UT#frag\",\"token\":\"$GOOD_TOKEN\"}"
run "invalid port in url"   '"error":"bad config"'     "{\"url\":\"https://127.0.0.1:99999\",\"token\":\"$GOOD_TOKEN\"}"

# Unreadable config and directory config must report "bad config", not "not configured".
mkdir -p "$WORK/cfg_dir"
out_dir=$(OMARCHY_JELLYFIN_CONFIG="$WORK/cfg_dir" "$PLUGIN/backend.sh" 2>&1)
if [[ "$out_dir" == *'"error":"bad config"'* ]]; then
  pass=$((pass + 1)); echo "  ok    directory config reports bad config"
else
  fail=$((fail + 1)); echo "  FAIL  directory config: $out_dir"
fi
printf '{"url":"%s","token":"%s"}' "$U" "$GOOD_TOKEN" >"$WORK/unreadable.json"
chmod 000 "$WORK/unreadable.json"
out_unr=$(OMARCHY_JELLYFIN_CONFIG="$WORK/unreadable.json" "$PLUGIN/backend.sh" 2>&1)
chmod 600 "$WORK/unreadable.json"
if [[ "$out_unr" == *'"error":"bad config"'* ]]; then
  pass=$((pass + 1)); echo "  ok    unreadable config reports bad config"
else
  fail=$((fail + 1)); echo "  FAIL  unreadable config: $out_unr"
fi

# jellyfin.py config must never print the raw token to stdout.
printf '{"url":"%s","token":"%s","web_base":"%s"}' "$U" "$GOOD_TOKEN" "$UT" >"$WORK/config.json"
cfg_out=$(OMARCHY_JELLYFIN_CONFIG="$WORK/config.json" python3 "$PLUGIN/jellyfin.py" config 2>&1)
if [[ "$cfg_out" != *"$GOOD_TOKEN"* ]] && [[ "$cfg_out" == *"$U"* ]]; then
  pass=$((pass + 1)); echo "  ok    jellyfin.py config does not print raw token to stdout"
else
  fail=$((fail + 1)); echo "  FAIL  jellyfin.py config leaked token or failed: $cfg_out"
fi

echo "credentials:"
run "a wrong token is still an auth failure" '"error":"auth failed"' "{\"url\":\"$U\",\"token\":\"nope\"}"
run "valid config polls"    '"ok":true' "{\"url\":\"$U\",\"token\":\"$GOOD_TOKEN\",\"web_base\":\"https://web.example\"}"
if [ "$(cat "$WORK/seen-token.txt" 2>/dev/null)" = "$GOOD_TOKEN" ]; then
  pass=$((pass + 1)); echo "  ok    the token on the wire is the token in the file"
else
  fail=$((fail + 1)); echo "  FAIL  sent '$(cat "$WORK/seen-token.txt" 2>/dev/null)' instead of the configured token"
fi
run "token pasted with stray whitespace" '"ok":true' "{\"url\":\"$U\",\"token\":\"  $GOOD_TOKEN \\n\"}"
run "web_base absent falls back to url"  '"ok":true' "{\"url\":\"$U\",\"token\":\"$GOOD_TOKEN\"}"
run "trailing slash on url"              '"ok":true' "{\"url\":\"$U/\",\"token\":\"$GOOD_TOKEN\"}"

DEAD="http://127.0.0.1:1"
ENDPOINT="$WORK/state/omarchy-jellyfin/endpoint.json"

echo "endpoint fallback:"
rm -f "$ENDPOINT"
run "LAN dead, public_url answers" '"endpoint":"public"' "{\"url\":\"$DEAD\",\"token\":\"$GOOD_TOKEN\",\"public_url\":\"$UT\"}"
if grep -q '"which": *"public"' "$ENDPOINT" 2>/dev/null; then
  pass=$((pass + 1)); echo "  ok    the public choice is remembered for the next poll"
else
  fail=$((fail + 1)); echo "  FAIL  endpoint.json does not record the public choice: $(cat "$ENDPOINT" 2>/dev/null)"
fi
# Verify sticky `since` is NOT overwritten on subsequent polls while fresh.
SINCE1=$(python3 -c "import json; print(json.load(open('$ENDPOINT'))['since'])")
read -r -t 0.15 < /dev/zero 2>/dev/null || true
run "second sticky public poll succeeds" '"endpoint":"public"' "{\"url\":\"$DEAD\",\"token\":\"$GOOD_TOKEN\",\"public_url\":\"$UT\"}"
SINCE2=$(python3 -c "import json; print(json.load(open('$ENDPOINT'))['since'])")
if [ "$SINCE1" = "$SINCE2" ]; then
  pass=$((pass + 1)); echo "  ok    sticky public poll does not overwrite since timestamp"
else
  fail=$((fail + 1)); echo "  FAIL  since changed on steady public poll: $SINCE1 -> $SINCE2"
fi

run "a control follows the same fallback" '"ok": true' "{\"url\":\"$DEAD\",\"token\":\"$GOOD_TOKEN\",\"public_url\":\"$UT\"}" control sess1 playpause
if [ "$(cat "$WORK/seen-token.txt" 2>/dev/null)" = "$GOOD_TOKEN" ]; then
  pass=$((pass + 1)); echo "  ok    the control carried the configured token"
else
  fail=$((fail + 1)); echo "  FAIL  control sent '$(cat "$WORK/seen-token.txt" 2>/dev/null)'"
fi
rm -f "$ENDPOINT"
run "public_url defaults to web_base" '"endpoint":"public"' "{\"url\":\"$DEAD\",\"token\":\"$GOOD_TOKEN\",\"web_base\":\"$UT\"}"
rm -f "$ENDPOINT"
run "LAN alive is reported as lan"  '"endpoint":"lan"' "{\"url\":\"$U\",\"token\":\"$GOOD_TOKEN\",\"public_url\":\"$DEAD\"}"
run "no public_url: LAN dead is still unreachable" '"error":"unreachable"' "{\"url\":\"$DEAD\",\"token\":\"$GOOD_TOKEN\"}"
run "public_url set to empty never leaves the LAN" '"error":"unreachable"' "{\"url\":\"$DEAD\",\"token\":\"$GOOD_TOKEN\",\"web_base\":\"$U\",\"public_url\":\"\"}"
run "a wrong token does not fail over" '"error":"auth failed"' "{\"url\":\"$U\",\"token\":\"nope\",\"public_url\":\"$DEAD\"}"

echo "public address & loopback-only plain-HTTP safety:"
rm -f "$ENDPOINT"
run "an http:// public_url is refused" '"error":"public_url must be https"' "{\"url\":\"$DEAD\",\"token\":\"$GOOD_TOKEN\",\"public_url\":\"$U\"}"
if [ ! -e "$WORK/seen-token.txt" ]; then
  pass=$((pass + 1)); echo "  ok    the token was never sent to the plain-HTTP public address"
else
  fail=$((fail + 1)); echo "  FAIL  the token reached a plain-HTTP public address"
fi
rm -f "$ENDPOINT" "$CATCH_LOG"
run "a redirect is refused, not followed" '"error":"http 302"' "{\"url\":\"$UR\",\"token\":\"$GOOD_TOKEN\"}"
run "a control refuses a redirect too" '"error": "http 302"' "{\"url\":\"$UR\",\"token\":\"$GOOD_TOKEN\"}" control sess1 playpause
if [ ! -e "$CATCH_LOG" ]; then
  pass=$((pass + 1)); echo "  ok    the redirect target never received the token"
else
  fail=$((fail + 1)); echo "  FAIL  the redirect target received the token: '$(cat "$CATCH_LOG")'"
fi
rm -f "$ENDPOINT"
run "an oversized response is refused" '"error":"response too large"' "{\"url\":\"$UB\",\"token\":\"$GOOD_TOKEN\"}"

rm -f "$ENDPOINT"
run "a public literal IP in url over http:// is refused" '"error":"url must be https unless it is a loopback address"' "{\"url\":\"http://203.0.113.10:8095\",\"token\":\"$GOOD_TOKEN\"}"
run "an RFC 1918 IP in url over http:// is refused" '"error":"url must be https unless it is a loopback address"' "{\"url\":\"http://10.20.30.40:8095\",\"token\":\"$GOOD_TOKEN\"}"
run "a 192.168.x.x IP in url over http:// is refused" '"error":"url must be https unless it is a loopback address"' "{\"url\":\"http://192.168.99.50:8095\",\"token\":\"$GOOD_TOKEN\"}"
run "EndpointRefused on url does not fail over to public_url" '"error":"url must be https unless it is a loopback address"' "{\"url\":\"http://10.20.30.40:8095\",\"token\":\"$GOOD_TOKEN\",\"public_url\":\"$UT\"}"
run "a control refuses a non-loopback IP over http://" '"error": "url must be https unless it is a loopback address"' "{\"url\":\"http://10.20.30.40:8095\",\"token\":\"$GOOD_TOKEN\"}" control sess1 playpause
run "a non-http scheme in url is refused" '"error":"url must be https unless it is a loopback address"' "{\"url\":\"file:///etc/passwd\",\"token\":\"$GOOD_TOKEN\"}"
run "an https:// url is accepted" '"ok":true' "{\"url\":\"$UT\",\"token\":\"$GOOD_TOKEN\"}"

# Ambient HTTP_PROXY / HTTPS_PROXY must be ignored (never contact proxy).
rm -f "$CATCH_LOG" "$ENDPOINT"
out_proxy=$(HTTP_PROXY="http://127.0.0.1:$CATCH_PORT" HTTPS_PROXY="http://127.0.0.1:$CATCH_PORT" \
  OMARCHY_JELLYFIN_CONFIG="$WORK/config.json" "$PLUGIN/backend.sh" 2>&1)
if [[ "$out_proxy" == *'"ok":true'* ]] && [ ! -e "$CATCH_LOG" ]; then
  pass=$((pass + 1)); echo "  ok    ambient HTTP_PROXY/HTTPS_PROXY are ignored"
else
  fail=$((fail + 1)); echo "  FAIL  ambient proxy handling: out=$out_proxy catch=$(cat "$CATCH_LOG" 2>/dev/null)"
fi

echo "control.py session_id validation:"
run "path traversal in control session_id refused" '"error": "invalid session id"' "{\"url\":\"$U\",\"token\":\"$GOOD_TOKEN\"}" control "../Users" playpause
run "slash in control session_id refused" '"error": "invalid session id"' "{\"url\":\"$U\",\"token\":\"$GOOD_TOKEN\"}" control "a/b" playpause
run "query injection in control session_id refused" '"error": "invalid session id"' "{\"url\":\"$U\",\"token\":\"$GOOD_TOKEN\"}" control "s1?api_key=x" playpause

echo "DNS/TLS deadlines, non-recursive failover, and flatten hardening:"
if python3 - "$PLUGIN" "$PORT" "$TLS_PORT" "$STALL_TLS_PORT" "$GOOD_TOKEN" "$WORK" <<'PY'
import json, os, socket, subprocess, sys, time
plugin, port, tls_port, stall_tls_port, token, work = sys.argv[1:7]
port, tls_port, stall_tls_port = int(port), int(tls_port), int(stall_tls_port)
sys.path.insert(0, plugin)
import jellyfin

seen_log = os.path.join(work, "seen-token.txt")
orig_getaddrinfo = socket.getaddrinfo

def expect_refused(fake_infos, label):
    if os.path.exists(seen_log):
        os.unlink(seen_log)
    socket.getaddrinfo = lambda h, p, *a, **kw: fake_infos
    try:
        try:
            jellyfin._call("lan", "http://box.local:%d" % port, token, "/Sessions", "GET", 2.0)
            raise AssertionError("%s: expected EndpointRefused" % label)
        except jellyfin.EndpointRefused:
            pass
        assert not os.path.exists(seen_log), "%s: token was sent!" % label
    finally:
        socket.getaddrinfo = orig_getaddrinfo

expect_refused([(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("203.0.113.5", port))], "public DNS")
expect_refused([(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("10.20.30.40", port))], "RFC1918 DNS")
expect_refused([(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("192.168.99.50", port))], "RFC1918 192.168 DNS")
expect_refused([
    (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", port)),
    (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("10.20.30.40", port)),
], "mixed loopback+RFC1918 DNS")
expect_refused([(socket.AF_INET6, socket.SOCK_STREAM, 6, "", ("::ffff:10.0.0.1", port, 0, 0))], "ipv4-mapped RFC1918")
expect_refused([(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("0.0.0.0", port))], "unspecified 0.0.0.0")

# Hostname resolving solely to loopback succeeds.
if os.path.exists(seen_log):
    os.unlink(seen_log)
socket.getaddrinfo = lambda h, p, *a, **kw: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", port))]
try:
    res = jellyfin._call("lan", "http://box.local:%d" % port, token, "/Sessions", "GET", 2.0)
    assert res == [], "unexpected result: %r" % (res,)
    assert open(seen_log).read() == token
finally:
    socket.getaddrinfo = orig_getaddrinfo

# 1. Bounded DNS deadline: stalled getaddrinfo aborts with TimeoutError within budget.
def slow_gai(h, p, *a, **kw):
    time.sleep(5.0)
    return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", port))]
socket.getaddrinfo = slow_gai
try:
    t0 = time.monotonic()
    try:
        jellyfin._call("lan", "http://slowdns.invalid:%d" % port, token, "/Sessions", "GET", 0.35)
        raise AssertionError("expected TimeoutError on stalled DNS")
    except TimeoutError:
        pass
    dt = time.monotonic() - t0
    assert dt < 1.0, "DNS deadline took too long: %.3fs" % dt
finally:
    socket.getaddrinfo = orig_getaddrinfo

# 2. Bounded TLS handshake deadline: stalled TLS peer aborts cleanly within budget.
t0 = time.monotonic()
try:
    jellyfin._call("public", "https://127.0.0.1:%d" % stall_tls_port, token, "/Sessions", "GET", 0.4)
    raise AssertionError("expected TimeoutError on stalled TLS handshake")
except TimeoutError:
    pass
dt_tls = time.monotonic() - t0
assert dt_tls < 1.2, "TLS handshake deadline took too long: %.3fs" % dt_tls

# 3. Non-recursive failover when endpoint.json is unwritable:
#    Pre-seed fresh sticky "public" in a read-only state directory where public is dead
#    and lan is alive -> must fall back to lan once without RecursionError!
ro_state = os.path.join(work, "ro_state")
ro_app = os.path.join(ro_state, "omarchy-jellyfin")
os.makedirs(ro_app, mode=0o700, exist_ok=True)
ro_ep = os.path.join(ro_app, "endpoint.json")
with open(ro_ep, "w") as f:
    json.dump({"which": "public", "since": time.time()}, f)
os.chmod(ro_app, 0o500)
orig_state_dir = jellyfin.STATE_DIR
orig_ep_file = jellyfin.ENDPOINT_FILE
orig_chosen = jellyfin._chosen
try:
    jellyfin.STATE_DIR = ro_app
    jellyfin.ENDPOINT_FILE = ro_ep
    jellyfin._chosen = None
    cfg = {
        "url": "http://127.0.0.1:%d" % port,
        "public_url": "https://127.0.0.1:1",
        "token": token,
        "web_base": "https://127.0.0.1:%d" % tls_port,
    }
    res = jellyfin.request(cfg, "/Sessions")
    assert res == [], "expected fallback to lan, got %r" % (res,)
    assert jellyfin._chosen[0] == "lan"
finally:
    os.chmod(ro_app, 0o700)
    jellyfin.STATE_DIR = orig_state_dir
    jellyfin.ENDPOINT_FILE = orig_ep_file
    jellyfin._chosen = orig_chosen

# 4. flatten.py hardening: MAX_STREAMS=25, string/control-char caps, reasons cap,
#    numeric bounds, session_id validation, web_url validation.
sessions_payload = []
for i in range(40):
    sessions_payload.append({
        "Id": "sess_%d" % i if i > 0 else "../bad/id",
        "UserName": "u\x00\x07" + ("x" * 200),
        "DeviceName": "dev\nline",
        "Client": "cli\r\n",
        "SupportsRemoteControl": True,
        "SupportsMediaControl": True,
        "PlayState": {"IsPaused": False, "PositionTicks": -500 if i == 0 else float("inf") if i == 1 else 100_000_000, "CanSeek": True},
        "TranscodingInfo": {
            "Bitrate": float("nan") if i == 0 else 50_000_000,
            "VideoCodec": "hevc",
            "TranscodeReasons": ["R%d" % k for k in range(30)],
        },
        "NowPlayingItem": {
            "Id": "item_%d" % i if i > 0 else "bad&id",
            "ServerId": "srv_1" if i != 2 else "bad/srv",
            "Name": "Title\x00" + ("A" * 400),
            "Type": "Movie",
            "RunTimeTicks": -100 if i == 0 else 36000000000,
        },
    })
# Feed JSON with NaN/Inf via Python json.dumps (default allow_nan=True) to test sanitization,
# plus non-dict session entry.
sessions_payload.insert(0, "not-a-dict")
proc = subprocess.run(
    ["python3", os.path.join(plugin, "flatten.py"), "https://jf.example", "https://jf.example", "lan"],
    input=json.dumps(sessions_payload),
    capture_output=True, text=True, check=True,
)
out = json.loads(proc.stdout)
assert out["ok"] is True
assert len(out["streams"]) == 25, "expected MAX_STREAMS=25, got %d" % len(out["streams"])
s0 = out["streams"][0]
assert s0["session_id"] is None and s0["controllable"] is False and s0["can_seek"] is False
assert s0["web_url"] is None  # bad item id
assert s0["position_sec"] == 0 and s0["duration_sec"] == 0 and s0["bitrate_mbps"] is None
assert len(s0["reasons"]) == 12
assert "\x00" not in s0["user"] and len(s0["user"]) <= 128
assert "\n" not in s0["device"] and "\r" not in s0["client"]
assert len(s0["title"]) <= 256
s1 = out["streams"][1]
assert s1["position_sec"] == 0  # +inf clamped safely to 0
assert s1["web_url"] == "https://jf.example/web/#/details?id=item_1&serverId=srv_1"
s2 = out["streams"][2]
assert s2["web_url"] is None  # invalid serverId rejected

# flatten.py rejects javascript: and non-loopback http:// web_base
for bad_base in ("javascript:alert(1)", "http://10.20.30.40:8095", "https://u:p@jf.example", "https://jf.example?x=1"):
    p2 = subprocess.run(
        ["python3", os.path.join(plugin, "flatten.py"), bad_base, "", "lan"],
        input=json.dumps([{"Id": "s1", "NowPlayingItem": {"Id": "m1", "ServerId": "sv1", "Name": "Film", "Type": "Movie"}}]),
        capture_output=True, text=True, check=True,
    )
    assert json.loads(p2.stdout)["streams"][0]["web_url"] is None, "accepted bad web_base: %s" % bad_base
PY
then
  pass=$((pass + 1)); echo "  ok    DNS/TLS deadlines, loopback boundary, non-recursive failover, and flatten hardening"
else
  fail=$((fail + 1)); echo "  FAIL  DNS/TLS deadlines, failover, or flatten hardening check failed"
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "backend config: all $pass assertions passed"
else
  echo "backend config: $fail of $((pass + fail)) failed"
fi
[ "$fail" -eq 0 ]
