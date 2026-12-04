# Jellyfin Now Playing — Omarchy bar widget

Who is watching Jellyfin, and **whether the server is transcoding for them** — with a remote for each
stream: play/pause, stop, next/previous, ±30s seek, volume and mute.

This is **not a read-only plugin**. Polling only reads, but every control button sends an authenticated
`POST` to your Jellyfin server, which passes the command to the client that is playing. See
[What it sends to the server](#what-it-sends-to-the-server).

Quiet when the server is reachable and nobody is watching. A *fault* stays visible and worded, because a
hidden widget and a broken widget must not look the same.

"Not yet" is not a fault. The bar starts about ten seconds before WiFi associates, so the first poll of every
boot fails. While a poll is failing the widget retries every **5s** and says nothing; it reports a fault only
after **45s of continuous failure**, and one success resets that clock. So a boot is quiet, a network blip is
quiet, and a genuinely dead server still speaks up within a minute.

## Configure

`~/.config/omarchy-jellyfin/config.json`, mode 600:

```json
{ "url": "https://<jellyfin-host>", "token": "<jellyfin api key>" }
```

Use a **dedicated** Jellyfin API key (Dashboard → API Keys). Jellyfin keys are unscoped, so a separate key
means revoking this machine's access never breaks anything else.

Plain `http://` is allowed **only** for loopback addresses (`127.0.0.0/8`, `::1`, `::ffff:127.0.0.0/104`).
All non-loopback `url` and `public_url` endpoints require verified `https://` so automatic LAN re-probes can
never send your API key over cleartext HTTP on untrusted or overlapping RFC 1918 networks.

## What it sends to the server

Every request goes directly to the Jellyfin server named in the config (`url` or `public_url`); ambient
`HTTP_PROXY`/`HTTPS_PROXY` environment variables are ignored/refused, and redirects are never followed.
Nothing is sent anywhere else.

| When | Request | Effect |
|------|---------|--------|
| Every poll | `GET /Sessions` (local poster cache only — zero network artwork I/O during poll) | Read only. |
| Async artwork fetch (after poll publishes) | `GET /Items/<id>/Images/Primary` (unauthenticated, byte-limited, sanitized and metadata-stripped locally) | Read only. |
| Play/pause, stop, next, previous | `POST /Sessions/<id>/Playing/<PlayPause\|Stop\|NextTrack\|PreviousTrack>` | **Write.** Changes playback on that client. |
| −30s / +30s | `GET /Sessions`, then `POST /Sessions/<id>/Playing/Seek` | **Write.** Moves the playback position. |
| Volume down / up, mute | `POST /Sessions/<id>/Command/<VolumeDown\|VolumeUp\|ToggleMute>` | **Write.** Changes volume or mute on that client. |

- Controls act only when a button is pressed (or `backend.sh control` is run); the widget never sends a
  command on its own. They affect **other people's streams too**: any session the key can see can be paused,
  stopped, skipped, seeked or muted from this bar.
- Jellyfin API keys are unscoped, so the key that lets the widget read sessions is also what authorises
  these writes — and everything else an API key can do on the server. Use a dedicated key, keep the config
  at mode 600, and revoke the key to cut this machine off.
- The plugin does not change the library, users or server settings, and deletes nothing.

## Install on a new machine

Requires Omarchy 4 ("Quattro", Quickshell bar). These steps are what a working install actually needs — each
trap below cost a debugging round on the first one.

```bash
# 1. Drop the plugin in place (dir name MUST be the manifest id)
mkdir -p ~/.config/omarchy/plugins
cp -r jellyfin-nowplaying ~/.config/omarchy/plugins/ky.jellyfin-nowplaying

# 2. Config — mode 600, outside the plugin dir so the token is never in the repo
mkdir -p ~/.config/omarchy-jellyfin
cat > ~/.config/omarchy-jellyfin/config.json <<'EOF'
{ "url": "https://<primary-jellyfin-url>",
  "token": "<dedicated jellyfin api key>",
  "web_base": "https://<public-jellyfin-url>",
  "public_url": "https://<public-jellyfin-url>" }
EOF
chmod 600 ~/.config/omarchy-jellyfin/config.json

# 3. Prove the data layer BEFORE touching the bar — this is why backend.sh exists
bash ~/.config/omarchy/plugins/ky.jellyfin-nowplaying/backend.sh

# 4. Register it in the bar, then restart the shell
#    Add {"id": "ky.jellyfin-nowplaying"} to bar.layout.right in ~/.config/omarchy/shell.json
omarchy-restart-shell
```

- **`web_base` is optional** but drives the click-through; without it the title links to `url`, which may not
  resolve off-network. Only `https://` or loopback `http://` bases without userinfo, query, or fragment are
  accepted.
- **`public_url` is optional** and is the API fallback: used only when `url` is unreachable, so the widget keeps
  working away from home. Both non-loopback `url` and `public_url` require verified `https://` — plain `http://`
  is permitted strictly for loopback (`127.0.0.0/8`, `::1`, `::ffff:127.0.0.0/104`), enforced at the socket
  before any token is sent. Ambient HTTP/HTTPS proxies and HTTP redirects are refused, and `/Sessions` replies
  over 4 MiB are rejected. `public_url` defaults to `web_base`; set it to `""` to disable fallback. After a
  fallback it stays on the public endpoint for 10 minutes before re-probing `url` in a single non-recursive pass.
  The popup shows `remote` while on that path. A wrong token or refused endpoint never fails over, and control
  `POST` commands never retry on the alternate endpoint once request bytes have been sent (preventing duplicate
  skips or toggles when both URLs reach the same server).
- **Bounded deadlines at every layer.** DNS resolution, TCP connect, non-blocking TLS handshakes, and HTTP
  header/body reads all share monotonic wall-clock deadlines inside `jellyfin.py`. `backend.sh` wraps every
  worker (`config`, `sessions`, `flatten`, `control`, `artwork`) with `timeout -k 2`, and `JellyfinService.qml`
  runs watchdog timers and exit-recovery hooks for every `Process` so `poll`, `action`, and `artwork` can never
  wedge.
- ⛔ **A bar widget goes in `bar.layout.right`, NOT the top-level `plugins[]` array.** That array is for overlay
  plugins (`cliamp`, `wallpaper-engine`); a bar widget listed there silently never appears. Put the entry in
  `bar.layout.right` alongside your other bar items, e.g. between `omarchy.tray` and a VPN widget.
- ⛔ **`omarchy-restart-shell`, not `omarchy-refresh-shell`.** Refresh only re-reads config and leaves the running
  Quickshell process untouched, so new plugin QML is never loaded.
- ⚠️ **If the widget is invisible with nothing in the logs, the Panel is missing `implicitWidth`/`implicitHeight`.**
  The bar allocates zero width and logs no error — the failure is silent and looks identical to "plugin not loaded."
  `Panel.qml` sets both deliberately; the zero-width case is also how it hides when nobody is watching.

## Test the backend without the widget

This is the point of keeping the fetch in a script — it can be proven from a terminal:

```bash
bash backend.sh                                  # uses the real config
OMARCHY_JELLYFIN_CONFIG=/tmp/other.json bash backend.sh
printf '%s' "$(cat fixture.json)" | python3 flatten.py   # transform alone, against a saved response
bash backend.sh artwork '[{"item_id":"<id>","tag":"<tag>"}]'
```

Expected shapes:

```
{"ok":true,"error":null,"streams":[…],"endpoint":"lan"}  # streams: [] when nobody is watching
{"ok":false,"error":"not configured","streams":[]}       # exit 1 — no config file
{"ok":false,"error":"bad config","streams":[]}           # exit 1 — file unreadable, or url/token invalid
{"ok":false,"error":"auth failed","streams":[]}          # exit 1 — the server rejected the token
{"ok":false,"error":"timed out","streams":[]}            # exit 1 — worker exceeded its wall-clock deadline
{"ok":false,"error":"unreachable","streams":[]}          # exit 1
```

`bad config` and `auth failed` are kept strictly apart. A config mistake reported as an auth failure sends you
to Dashboard → API Keys, where everything looks correct, while the real fault goes unnamed.

The five suites run with no server and no credentials:

```bash
node Readiness.test.js          # the grace-window decision table
bash backend-config.test.sh     # config parsing, transport boundary, failover, and control safety
bash state-write-safety.test.sh # what the state writes refuse to follow
bash poster-fetch.test.sh       # async artwork worker, strict sanitization/metadata stripping, and QML guards
bash plain-text.test.sh         # every Text in every .qml renders as plain text
```

## Requirements

Omarchy 4 ("Quattro", Quickshell bar), plus `bash`, `python3` (standard library only), `sed`, and GNU
`timeout` — all present on a stock Omarchy install. Nothing else is pulled in.

Local state written by the plugin is confined to `~/.local/state/omarchy-jellyfin/` (`endpoint.json` for
failover memory and `posters/` for sanitized local poster thumbnails, capped at 32 files, written atomically
through symlink-safe directory descriptors).

## Remove

```bash
# 1. Take it out of the bar: delete the {"id": "ky.jellyfin-nowplaying"} entry
#    from bar.layout.right in ~/.config/omarchy/shell.json
# 2. Drop the plugin
rm -rf ~/.config/omarchy/plugins/ky.jellyfin-nowplaying
# 3. Drop the config and local state/poster cache
rm -rf ~/.config/omarchy-jellyfin ~/.local/state/omarchy-jellyfin
# 4. Reload the bar
omarchy-restart-shell
```

Then revoke the Jellyfin API key in Dashboard → API Keys. Using a dedicated key is what makes that a
one-click action with no side effects.

## Files

| File | Role |
|---|---|
| `manifest.json` | Identity, `bar-widget` kind, `refreshIntervalSec` setting |
| `backend.sh` | Entry point for `poll`, `control`, and `artwork` with `timeout -k 2` outer deadlines |
| `jellyfin.py` | Config validation, loopback-only plain-HTTP / verified HTTPS transport, bounded DNS/TLS/IO, non-recursive failover, strict image sanitization, and safe state/cache I/O |
| `flatten.py` | Turns `/Sessions` into one bounded flat line using the local poster cache only (zero network I/O) |
| `control.py` | One validated command to one session. Separate route for transport vs general commands |
| `JellyfinService.qml` | Poll cadence, async artwork worker with negative-cache cooldown, watchdog timers, and sanitized state |
| `Panel.qml` | Bar button + popout. Presentation only, with strict `file:///` poster and `http(s)://` link guards |
| `Readiness.qml` / `.js` | When to poll, and when a failure is old enough to be worth showing |
| `Readiness.test.js` | `node Readiness.test.js` — the grace-window decision table |
| `backend-config.test.sh` | `bash backend-config.test.sh` — config parsing, loopback boundary, DNS/TLS deadlines, non-recursive failover, and control/flatten hardening |
| `state-write-safety.test.sh` | `bash state-write-safety.test.sh` — state writes never follow a planted symlink and refuse unsafe ancestors |
| `poster-fetch.test.sh` | `bash poster-fetch.test.sh` — decoupled async artwork worker, strict PNG/JPEG/WebP/GIF sanitization & metadata stripping, safe caching, and QML guards |
| `plain-text.test.sh` | `bash plain-text.test.sh` — every Text element in every `.qml` sets `textFormat: Text.PlainText` |
| `jellyfin.png` / `.svg` | Bar icon and popup header mark (Apache-2.0 — see `LICENSE-APACHE-2.0`) |

## Preview image

`preview.png` shows *Night of the Living Dead* (1968), which is in the public domain in the US — its
original release prints omitted the copyright notice, so neither the film nor its poster art is under
copyright. The poster is the 1968 one-sheet from
[Wikimedia Commons](https://commons.wikimedia.org/wiki/File:Night_Of_The_Living_Dead_(1968)_-_Poster.jpg),
also public domain.

Everything identifying is a placeholder: `demo` for the viewer, `Living Room` for the device, and a
generic `1080p - H264 - SDR` in place of the real stream label — that line otherwise carries the
release-group tag from the actual file, which has no business in a published screenshot. No real
library metadata is reproduced anywhere in this repository.

## Credits and trademarks

Icon from [dashboard-icons](https://github.com/homarr-labs/dashboard-icons) (`jellyfin.svg`,
`jellyfin.png`), licensed **Apache-2.0** (see `LICENSE-APACHE-2.0`).

The Jellyfin name and logo are trademarks of the Jellyfin project, used here for identification
only. This plugin is not affiliated with or endorsed by it. Plugin code is MIT — see `LICENSE`.

## Transport controls

Each stream gets its own row: previous, −30s, play/pause, +30s, next, stop, and
mute/volume down/up.

Controls target the **session**, not the item. Jellyfin routes commands to the client that is
playing, so two devices watching the same film are two independent remotes — which is why the
buttons sit per-stream rather than once at the bottom.

- **`controllable` requires BOTH `SupportsRemoteControl` and `SupportsMediaControl`** (and a valid
  `session_id` matching `^[A-Za-z0-9_-]{1,128}$`). When false the buttons grey out and the panel names the
  client that cannot be driven, rather than leaving a dead row to be guessed at.
- **Seek is absolute-only on Jellyfin**, so `control.py` reads a fresh `PositionTicks` and computes
  the target itself instead of trusting the panel's number, which is up to one poll interval stale.
  It clamps to just short of the runtime: seeking past the end makes a client stop dead rather than
  advance.
- **Transport and general commands are different routes.** `POST /Sessions/<id>/Playing/<verb>` for
  PlayPause/Stop/NextTrack/PreviousTrack/Seek, `POST /Sessions/<id>/Command/<verb>` for
  VolumeUp/VolumeDown/ToggleMute. Sending one to the other's path 404s.
- **Commands never report their own result.** The next poll is the authority — a pause the client
  refused must not render as paused just because it was asked for. The confirming poll is deferred
  400ms, because the client ACKs through Jellyfin before it has applied anything.
- **No post-send failover on control `POST`s.** A control command only fails over to the alternate
  endpoint if the first endpoint fails before any HTTP request bytes are sent (DNS, TCP connect, or
  TLS handshake). If the connection drops, times out, or returns an HTTP error after the `POST` is
  sent, the error is reported without retrying the alternate URL so one click cannot skip two tracks
  or toggle a setting twice.

```bash
./backend.sh control <session_id> playpause   # next previous stop back30 fwd30 volup voldown mute
```

## Poster artwork

Each stream shows a poster: the **series** poster for an episode, the item's own `Primary` for a
film. Content with no artwork simply shows no thumbnail.

Key design guarantees:

- **Decoupled from playback publication.** `flatten.py` checks only the local validated poster cache (zero
  network I/O during poll) and emits `poster_target` for uncached items. `JellyfinService.qml` publishes the
  stream list immediately and invokes `backend.sh artwork` asynchronously afterward, updating `svc.streams`
  in-place when posters finish. Failed or rejected posters enter a 60s negative-cache cooldown in QML so
  bad artwork is not retried on every poll.
- **Strict image sanitization and metadata stripping.** Artwork downloads are unauthenticated, capped at
  **1 MiB**, **2048 px** per side, and **4,194,304 pixels**, and strictly sanitized before touching disk:
  - **PNG:** verifies CRCs on every chunk, validates `(color_type, bit_depth)`, `PLTE`/`tRNS`, and contiguous
    `IDAT`, rejects APNG (`acTL`/`fcTL`/`fdAT`), stream-decompresses `IDAT` against the exact expected scanline
    size (including Adam7) and zlib EOF to stop decompression bombs, requires `IEND` with no trailing bytes,
    and strips **all** ancillary chunks except validated optional `tRNS`.
  - **JPEG:** walks the full stream `SOI`..`EOI` (handling `FF 00` stuffing and `FF D0-D7` restarts), requires
    a single 8-bit `SOF0`/`SOF1`/`SOF2` and `<= 16` `SOS` scans, rejects `DNL` and trailing bytes, and strips
    **all** `APP*` and `COM` metadata segments.
  - **WebP:** checks exact RIFF length, rejects animated (`VP8X` anim bit / `ANIM` / `ANMF`), validates
    `VP8 `/`VP8L` dimensions, strips `ICCP`/`EXIF`/`XMP `/unknown chunks, and rebuilds a clean RIFF container.
  - **GIF:** rejects multi-frame GIFs, validates dimensions and LZW minimum code size, strips
    Comment/Application/PlainText extensions (keeping only an optional 4-byte GCE), and requires `0x3B` with
    no trailing bytes.
- **Verified cache reads and strict QML image guard.** Only sanitized bytes are written atomically under
  `~/.local/state/omarchy-jellyfin/posters/` (capped at 32 files, stale `.tmp` files pruned after 60s). Every
  cache read re-verifies ownership, regular-file status, and sanitization idempotence, evicting legacy
  unstripped files automatically. `Panel.qml` gates `Image.source` strictly on a hashed local `file:///`
  poster URI regex with explicit `sourceSize.width` and `sourceSize.height`.

> **Editing `Panel.qml` requires `omarchy-restart-shell`.** Plugin hot-reload picks up `backend.sh`
> and the Python helpers, but keeps serving a cached compile of the QML — the edit appears to do
> nothing, and errors report against line numbers from the old file.

## Notes

- **`TranscodingInfo` only appears while Jellyfin is actually transcoding**, so its presence *is* the
  transcode signal — no inferring from codec names. On direct play the bitrate is read from the video
  `MediaStream` instead.
- **Do not gate the poster's `visible` on `status === Image.Ready`.** An `Image` that starts invisible
  at zero layout width is never driven to load, so the status it waits for never arrives and the
  poster silently never appears — with nothing in the logs.
- Colours come from Omarchy's own theme objects, so it follows theme switches with nothing to maintain.
- A failed poll keeps the last known streams and marks them stale rather than blanking.
- The 45s grace window is measured as real elapsed time, accumulated one poll at a time and sanity-checked
  against the delay actually scheduled.
