#!/usr/bin/env python3
"""Shared Jellyfin plumbing: config, and one request path with endpoint failover.

Two addresses. `url` is the LAN endpoint and is always tried first; `public_url`
is reached only when the LAN one fails, so the widget keeps working away from
home without dragging an all-day poll across the public edge (Traefik +
geoblock + CrowdSec + rate-limit) while at home. Both the poll and the transport
controls come through here, so a command sent away from home takes the same
road as the poll that showed the stream. Same design as ky.nzbget-queue.

As a script:
    jellyfin.py config      print url / token / web_base / public_url, one per line
    jellyfin.py sessions    print the chosen endpoint name, its base, then /Sessions

The token is read from the config file path, never taken from argv, so it stays
out of `ps`.
"""

import hashlib
import http.client
import io
import ipaddress
import json
import os
import pathlib
import re
import socket
import stat
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib

CONFIG = os.environ.get("OMARCHY_JELLYFIN_CONFIG") or os.path.expanduser(
    "~/.config/omarchy-jellyfin/config.json"
)
STATE_DIR = os.path.join(
    os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"),
    "omarchy-jellyfin",
)
ENDPOINT_FILE = os.path.join(STATE_DIR, "endpoint.json")

# Long enough that moving around the house does not thrash the choice, short
# enough that coming home restores the LAN path without intervention.
PUBLIC_STICKY_SEC = 600
LAN_TIMEOUT = 2.5
PUBLIC_TIMEOUT = 10
# Artwork requests are strictly bounded both per request and across a whole poll
# so slow or numerous uncached posters can never stall playback status updates.
ARTWORK_LAN_TIMEOUT = 1.5
ARTWORK_PUBLIC_TIMEOUT = 2.0
ARTWORK_POLL_BUDGET_SEC = 2.0
MAX_ARTWORK_FETCHES_PER_POLL = 4

# A reply is read up to this many bytes and no further. /Sessions for a busy
# server is tens of KB; anything past this is not Jellyfin answering us.
MAX_RESPONSE_BYTES = 4 * 1024 * 1024

# Poster thumbnails are requested at maxHeight=180 (~10-40 KB). Cap both the
# network transfer and the decoded image dimensions so a misbehaving server
# cannot exhaust memory or disk, and bound the on-disk poster cache.
MAX_ARTWORK_BYTES = 1 * 1024 * 1024
MAX_IMAGE_DIM = 4096
MAX_IMAGE_PIXELS = 8 * 1024 * 1024
MAX_CACHED_POSTERS = 32

_SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
_IMAGE_EXTS = ("jpg", "png", "webp", "gif")
_ALLOWED_IMAGE_CTYPES = frozenset({
    "image/jpeg",
    "image/jpg",
    "image/png",
    "image/webp",
    "image/gif",
    "application/octet-stream",
})


class AuthError(Exception):
    """Bad credentials. Deliberately never triggers endpoint failover: retrying a
    wrong token against a public edge is how you get banned by your own rate
    limiter."""


class EndpointRefused(Exception):
    """The endpoint is not one the token may be sent to, or its reply is not one we
    will parse. The message is what the widget shows."""


# Loopback, RFC 1918, link-local, carrier-grade NAT (overlay VPNs) and IPv6 ULA.
# Spelled out rather than ipaddress.is_private, which also covers reserved,
# unspecified and documentation ranges.
_PRIVATE_NETS = (
    ipaddress.ip_network("127.0.0.0/8"),
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("169.254.0.0/16"),
    ipaddress.ip_network("100.64.0.0/10"),
    ipaddress.ip_network("::1/128"),
    ipaddress.ip_network("fc00::/7"),
    ipaddress.ip_network("fe80::/10"),
)

_HTTP_PRIVATE_MSG = "url must be https unless it is a private or loopback address"


def _is_private_ip(addr):
    """True when addr is a private, link-local, or loopback IP address."""
    try:
        ip = ipaddress.ip_address(addr.split("%", 1)[0]) if isinstance(addr, str) else addr
    except ValueError:
        return False
    if getattr(ip, "ipv4_mapped", None) is not None:
        ip = ip.ipv4_mapped
    return any(ip.version == net.version and ip in net for net in _PRIVATE_NETS)


def _remaining(deadline):
    """Seconds remaining until monotonic `deadline`, or TimeoutError if elapsed."""
    rem = deadline - time.monotonic()
    if rem <= 0:
        raise TimeoutError("request deadline exceeded")
    return rem


class _DeadlineRawIO(io.RawIOBase):
    """Raw readable stream backed by a _DeadlineSocket."""

    def __init__(self, dsock):
        self._dsock = dsock

    def readable(self):
        return True

    def readinto(self, b):
        self._checkClosed()
        while True:
            try:
                return self._dsock.recv_into(b)
            except InterruptedError:
                continue

    def close(self):
        if not self.closed:
            super().close()
            self._dsock._decref_io()


class _DeadlineSocket:
    """Socket wrapper enforcing a shared monotonic wall-clock deadline on every
    send, recv, and makefile() read so slowloris headers or slow-drip bodies
    cannot reset a per-read socket timeout indefinitely."""

    def __init__(self, sock, deadline):
        self._sock = sock
        self._deadline = deadline
        self._io_refs = 0
        self._closed = False

    def _arm(self):
        rem = _remaining(self._deadline)
        self._sock.settimeout(rem)
        return rem

    def recv(self, bufsize, flags=0):
        self._arm()
        return self._sock.recv(bufsize, flags) if flags else self._sock.recv(bufsize)

    def recv_into(self, buf, nbytes=0, flags=0):
        self._arm()
        if flags:
            return self._sock.recv_into(buf, nbytes, flags)
        if nbytes:
            return self._sock.recv_into(buf, nbytes)
        return self._sock.recv_into(buf)

    def send(self, data, flags=0):
        self._arm()
        return self._sock.send(data, flags) if flags else self._sock.send(data)

    def sendall(self, data, flags=0):
        view = memoryview(data)
        total = len(view)
        sent = 0
        while sent < total:
            n = self.send(view[sent:], flags)
            if n == 0:
                raise OSError("socket connection broken")
            sent += n

    def makefile(self, mode="r", buffering=None, *args, **kwargs):
        if "r" not in mode or "w" in mode:
            raise ValueError("only read mode is supported")
        self._io_refs += 1
        raw = _DeadlineRawIO(self)
        if buffering == 0:
            return raw
        bufsize = (
            io.DEFAULT_BUFFER_SIZE
            if (buffering is None or buffering < 0)
            else buffering
        )
        return io.BufferedReader(raw, buffer_size=bufsize)

    def _decref_io(self):
        self._io_refs -= 1
        if self._closed and self._io_refs <= 0:
            self._sock.close()

    def close(self):
        if not self._closed:
            self._closed = True
            if self._io_refs <= 0:
                self._sock.close()

    def settimeout(self, value):
        if value is None:
            return
        rem = _remaining(self._deadline)
        self._sock.settimeout(min(float(value), rem))

    def __getattr__(self, name):
        return getattr(self._sock, name)


class _PrivateHTTPConnection(http.client.HTTPConnection):
    """Plain HTTP connection restricted to private or loopback IP addresses.

    Resolves the host once, requires every returned IP to be private/loopback,
    connects directly to that verified sockaddr (eliminating DNS-rebinding
    TOCTOU), and checks getpeername() before returning so the API token is
    never written to a public peer.
    """

    _deadline = None

    def connect(self):
        if self._tunnel_host:
            raise EndpointRefused("http proxy tunnel is not allowed")
        infos = socket.getaddrinfo(self.host, self.port, 0, socket.SOCK_STREAM)
        if not infos or not all(_is_private_ip(info[4][0]) for info in infos):
            raise EndpointRefused(_HTTP_PRIVATE_MSG)
        last_err = None
        for af, socktype, proto, _canonname, sockaddr in infos:
            sock = None
            try:
                sock = socket.socket(af, socktype, proto)
                if self._deadline is not None:
                    sock.settimeout(_remaining(self._deadline))
                elif self.timeout is not socket._GLOBAL_DEFAULT_TIMEOUT:
                    sock.settimeout(self.timeout)
                if self.source_address:
                    sock.bind(self.source_address)
                sock.connect(sockaddr)
                if not _is_private_ip(sock.getpeername()[0]):
                    raise EndpointRefused(_HTTP_PRIVATE_MSG)
                try:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
                self.sock = (
                    _DeadlineSocket(sock, self._deadline)
                    if self._deadline is not None
                    else sock
                )
                return
            except EndpointRefused:
                if sock is not None:
                    sock.close()
                raise
            except OSError as e:
                last_err = e
                if sock is not None:
                    sock.close()
                if self._deadline is not None and time.monotonic() >= self._deadline:
                    raise TimeoutError("request deadline exceeded") from e
        if last_err is not None:
            raise last_err
        raise EndpointRefused(_HTTP_PRIVATE_MSG)


class _DeadlineHTTPSConnection(http.client.HTTPSConnection):
    """HTTPS connection enforcing a shared monotonic deadline across TCP
    connect, proxy tunnel (if any), TLS handshake, and all reads/writes."""

    _deadline = None

    def connect(self):
        deadline = self._deadline
        if deadline is None:
            super().connect()
            return
        infos = socket.getaddrinfo(self.host, self.port, 0, socket.SOCK_STREAM)
        if not infos:
            raise OSError("getaddrinfo returns an empty list")
        sock = None
        last_err = None
        for af, socktype, proto, _canonname, sockaddr in infos:
            s = None
            try:
                s = socket.socket(af, socktype, proto)
                s.settimeout(_remaining(deadline))
                if self.source_address:
                    s.bind(self.source_address)
                s.connect(sockaddr)
                try:
                    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
                sock = s
                break
            except OSError as e:
                last_err = e
                if s is not None:
                    s.close()
                if time.monotonic() >= deadline:
                    raise TimeoutError("request deadline exceeded") from e
        if sock is None:
            raise last_err or OSError("unable to connect")
        try:
            if self._tunnel_host:
                self.sock = _DeadlineSocket(sock, deadline)
                self._tunnel()
                server_hostname = self._tunnel_host
            else:
                server_hostname = self.host
            sock.settimeout(_remaining(deadline))
            tls_sock = self._context.wrap_socket(sock, server_hostname=server_hostname)
            self.sock = _DeadlineSocket(tls_sock, deadline)
        except Exception:
            try:
                sock.close()
            except OSError:
                pass
            self.sock = None
            raise


class _PrivateHTTPHandler(urllib.request.HTTPHandler):
    """Enforce the private-address boundary on every plain-HTTP connection."""

    def http_open(self, req):
        if req.has_proxy():
            raise EndpointRefused("http cannot use a proxy")
        return self.do_open(_PrivateHTTPConnection, req)


class _HttpsOnlyProxyHandler(urllib.request.ProxyHandler):
    """Never send plain-HTTP LAN traffic through an environment HTTP proxy."""

    def __init__(self):
        proxies = {
            k: v for k, v in urllib.request.getproxies().items()
            if k.lower() == "https"
        }
        super().__init__(proxies)


class _NoRedirects(urllib.request.HTTPRedirectHandler):
    """urllib copies request headers onto a redirected request, so following a 3xx
    would replay the Authorization header to wherever Location points. Returning
    None makes the redirect surface as an HTTPError instead."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _deadline_opener(deadline):
    """Build a urllib opener whose HTTP and HTTPS connections enforce the
    private-address boundary, refuse redirects, strip plain-HTTP proxies, and
    abort any socket operation once monotonic `deadline` has elapsed."""

    class _HTTPConn(_PrivateHTTPConnection):
        _deadline = deadline

    class _HTTPSConn(_DeadlineHTTPSConnection):
        _deadline = deadline

    class _HTTPHandler(_PrivateHTTPHandler):
        def http_open(self, req):
            if req.has_proxy():
                raise EndpointRefused("http cannot use a proxy")
            return self.do_open(_HTTPConn, req)

    class _HTTPSHandler(urllib.request.HTTPSHandler):
        def https_open(self, req):
            return self.do_open(_HTTPSConn, req, context=self._context)

    return urllib.request.build_opener(
        _HttpsOnlyProxyHandler, _HTTPHandler, _HTTPSHandler, _NoRedirects
    )


def _validate_url(which, url):
    parts = urllib.parse.urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise EndpointRefused(
            "public_url must be https" if which == "public" else _HTTP_PRIVATE_MSG
        )
    if which != "lan" and parts.scheme != "https":
        raise EndpointRefused("public_url must be https")
    if parts.scheme == "http":
        try:
            ip = ipaddress.ip_address(parts.hostname.split("%", 1)[0])
        except ValueError:
            ip = None
        if ip is not None and not _is_private_ip(ip):
            raise EndpointRefused(_HTTP_PRIVATE_MSG)


def load_config():
    """-> dict with url, token, web_base, public_url. Raises ValueError with the
    fault name backend.sh reports ("not configured" / "bad config")."""
    try:
        with open(CONFIG) as fh:
            c = json.load(fh)
    except FileNotFoundError:
        raise ValueError("not configured")
    except Exception:
        raise ValueError("bad config")
    if not isinstance(c, dict):
        raise ValueError("bad config")

    url = str(c.get("url") or "").strip().rstrip("/")
    # Stripped because a key pasted from Jellyfin's dashboard often carries a
    # trailing newline, which the server rejects as an invalid token.
    token = str(c.get("token") or "").strip()
    # web_base is for BROWSER links; it falls back to url when unset.
    web_base = (str(c.get("web_base") or "").strip().rstrip("/")) or url
    # public_url is the API fallback. It defaults to web_base because the public
    # web UI is the same Jellyfin and serves the API too. An explicit "" opts out.
    if "public_url" in c:
        public_url = str(c.get("public_url") or "").strip().rstrip("/")
    else:
        public_url = web_base
    if public_url == url:
        public_url = ""   # the same address twice is not a fallback
    return {"url": url, "token": token, "web_base": web_base, "public_url": public_url}


def _open_dir_at(parent_fd, name, create):
    """Open one path component relative to its parent's descriptor.

    O_NOFOLLOW makes a symlink at this component an error rather than a
    redirect; creating with mkdir(dir_fd=...) means a missing component is made
    inside the directory we already hold, not wherever the path now points.
    """
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        return os.open(name, flags, dir_fd=parent_fd)
    except FileNotFoundError:
        if not create:
            raise
        try:
            os.mkdir(name, 0o700, dir_fd=parent_fd)
        except FileExistsError:
            pass  # raced with another run of ourselves; the open below re-checks it
        return os.open(name, flags, dir_fd=parent_fd)


def _check_ancestor(fd):
    """A directory above the state directory must be one nobody else can swap
    our path out of: owned by root or by us, and not writable by others --
    unless it is root-owned and sticky (/tmp), where others may add entries
    but cannot rename or remove ours.
    """
    st = os.fstat(fd)
    if st.st_uid not in (0, os.getuid()):
        raise PermissionError("a directory above the state directory is not ours")
    if st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        if not (st.st_uid == 0 and st.st_mode & stat.S_ISVTX):
            raise PermissionError("a directory above the state directory is writable by others")


def _state_dir_fd():
    """A descriptor for the state directory, or an exception.

    The directory is reached by walking its absolute path one component at a
    time from "/", each opened O_NOFOLLOW relative to the descriptor of the one
    before and owner-checked before the walk continues. No component is ever
    looked up by path, so a symlink swapped in anywhere along it -- including
    ~/.local/state itself -- is refused instead of followed, and nothing can be
    renamed out from under a directory we have already checked.

    Every state read and write then goes through the returned descriptor, so
    the state directory cannot be swapped between this check and its use.
    """
    path = os.path.abspath(STATE_DIR)
    parts = [p for p in path.split(os.sep) if p]
    if not parts:
        raise PermissionError("state directory cannot be /")
    fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        _check_ancestor(fd)
        for i, name in enumerate(parts):
            if name in (".", ".."):
                raise PermissionError("state path is not normalised")
            last = i == len(parts) - 1
            nfd = _open_dir_at(fd, name, create=True)
            os.close(fd)
            fd = nfd
            if not last:
                _check_ancestor(fd)
        st = os.fstat(fd)
        if st.st_uid != os.getuid():
            raise PermissionError("state directory is not ours")
        if st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
            # Anyone who can write here can plant the file we are about to open.
            raise PermissionError("state directory is writable by others")
    except Exception:
        os.close(fd)
        raise
    return fd


def _load_json(path, default):
    dfd = None
    try:
        dfd = _state_dir_fd()
        fd = os.open(os.path.basename(path), os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dfd)
        with os.fdopen(fd) as f:
            return json.load(f)
    except Exception:
        return default
    finally:
        if dfd is not None:
            os.close(dfd)


def _save_json(path, data):
    """Publish state atomically, without trusting anything already on disk.

    The temp name is random and created with O_EXCL, so a file already sitting
    at that name is a failure rather than something to write through; O_NOFOLLOW
    means a symlink there is never followed. Without both, the predictable
    "<file>.tmp" name let anything that could write this directory choose which
    file the poll truncated.
    """
    name = os.path.basename(path)
    dfd = None
    tmp = None
    try:
        dfd = _state_dir_fd()
        tmp = ".%s.%s.tmp" % (name, os.urandom(8).hex())
        fd = os.open(
            tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd
        )
        with os.fdopen(fd, "w") as f:
            json.dump(data, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, name, src_dir_fd=dfd, dst_dir_fd=dfd)
        tmp = None
    except Exception:
        pass  # remembering the endpoint is an optimisation, never a requirement
    finally:
        if dfd is not None:
            if tmp is not None:
                try:
                    os.unlink(tmp, dir_fd=dfd)
                except OSError:
                    pass
            os.close(dfd)


def _valid_dims(width, height):
    return (
        1 <= width <= MAX_IMAGE_DIM
        and 1 <= height <= MAX_IMAGE_DIM
        and (width * height) <= MAX_IMAGE_PIXELS
    )


def _validate_png(data):
    n = len(data)
    if n < 45 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos = 8
    dims = None
    saw_idat = False
    saw_iend = False
    while pos + 12 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk_end = pos + 12 + length
        if chunk_end > n:
            return None
        chunk_data = data[pos + 8 : pos + 8 + length]
        crc = struct.unpack(">I", data[pos + 8 + length : chunk_end])[0]
        if pos == 8:
            if ctype != b"IHDR" or length != 13:
                return None
            if (zlib.crc32(ctype + chunk_data) & 0xFFFFFFFF) != crc:
                return None
            width, height, bit_depth, color_type, comp, filt, interlace = struct.unpack(
                ">IIBBBBB", chunk_data
            )
            if (
                comp != 0
                or filt != 0
                or interlace not in (0, 1)
                or color_type not in (0, 2, 3, 4, 6)
                or bit_depth not in (1, 2, 4, 8, 16)
                or not _valid_dims(width, height)
            ):
                return None
            dims = (width, height)
        elif ctype == b"IDAT":
            saw_idat = True
        elif ctype == b"IEND":
            if length != 0 or (zlib.crc32(ctype) & 0xFFFFFFFF) != crc:
                return None
            saw_iend = True
            pos = chunk_end
            break
        pos = chunk_end
    if dims is None or not saw_idat or not saw_iend or pos != n:
        return None
    return "png"


def _validate_jpeg(data):
    n = len(data)
    if n < 4 or data[:2] != b"\xff\xd8":
        return None
    trimmed = data.rstrip(b"\x00")
    if len(trimmed) < 4 or not trimmed.endswith(b"\xff\xd9"):
        return None
    pos = 2
    dims = None
    saw_sos = False
    while pos < n:
        if data[pos] != 0xFF:
            return None
        while pos < n and data[pos] == 0xFF:
            pos += 1
        if pos >= n:
            return None
        marker = data[pos]
        pos += 1
        if marker == 0xD9:
            break
        if marker in (0x00, 0x01, 0xD8) or (0xD0 <= marker <= 0xD7):
            continue
        if pos + 2 > n:
            return None
        seg_len = struct.unpack(">H", data[pos : pos + 2])[0]
        if seg_len < 2 or pos + seg_len > n:
            return None
        if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCF):
            if seg_len < 7:
                return None
            height, width = struct.unpack(">HH", data[pos + 3 : pos + 7])
            dims = (width, height)
        if marker == 0xDA:
            saw_sos = True
            break
        pos += seg_len
    if not saw_sos or dims is None or not _valid_dims(*dims):
        return None
    return "jpg"


def _validate_webp(data):
    n = len(data)
    if n < 20 or data[:4] != b"RIFF" or data[8:12] != b"WEBP":
        return None
    riff_size = struct.unpack("<I", data[4:8])[0]
    if riff_size < 12 or riff_size + 8 > n:
        return None
    chunk_id = data[12:16]
    chunk_size = struct.unpack("<I", data[16:20])[0]
    if 20 + chunk_size > riff_size + 8:
        return None
    if chunk_id == b"VP8 ":
        if chunk_size < 10 or (data[20] & 1) != 0 or data[23:26] != b"\x9d\x01\x2a":
            return None
        width = struct.unpack("<H", data[26:28])[0] & 0x3FFF
        height = struct.unpack("<H", data[28:30])[0] & 0x3FFF
    elif chunk_id == b"VP8L":
        if chunk_size < 5 or data[20] != 0x2F:
            return None
        bits = struct.unpack("<I", data[21:25])[0]
        width = (bits & 0x3FFF) + 1
        height = ((bits >> 14) & 0x3FFF) + 1
    elif chunk_id == b"VP8X":
        if chunk_size < 10:
            return None
        width = (data[24] | (data[25] << 8) | (data[26] << 16)) + 1
        height = (data[27] | (data[28] << 8) | (data[29] << 16)) + 1
    else:
        return None
    if not _valid_dims(width, height):
        return None
    return "webp"


def _validate_gif(data):
    if len(data) < 14 or data[:6] not in (b"GIF87a", b"GIF89a"):
        return None
    if data[-1:] != b"\x3b":
        return None
    width, height = struct.unpack("<HH", data[6:10])
    if not _valid_dims(width, height):
        return None
    return "gif"


def validate_image(data):
    """Return canonical image extension ('jpg', 'png', 'webp', 'gif') if data is a
    structurally valid raster image within size and dimension limits, else None."""
    if not isinstance(data, (bytes, bytearray)) or not (0 < len(data) <= MAX_ARTWORK_BYTES):
        return None
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return _validate_png(data)
    if data[:2] == b"\xff\xd8":
        return _validate_jpeg(data)
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return _validate_webp(data)
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return _validate_gif(data)
    return None


def _posters_dir_fd():
    """Descriptor and absolute path for the verified local poster cache directory."""
    sfd = _state_dir_fd()
    pfd = None
    try:
        pfd = _open_dir_at(sfd, "posters", create=True)
        st = os.fstat(pfd)
        if st.st_uid != os.getuid():
            raise PermissionError("posters directory is not ours")
        if st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
            raise PermissionError("posters directory is writable by others")
        posters_dir = os.path.join(os.path.abspath(STATE_DIR), "posters")
        return pfd, posters_dir
    except Exception:
        if pfd is not None:
            os.close(pfd)
        raise
    finally:
        os.close(sfd)


def _read_cached_poster(pfd, posters_dir, key):
    for ext in _IMAGE_EXTS:
        fname = "%s.%s" % (key, ext)
        fd = None
        try:
            fd = os.open(fname, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=pfd)
            st = os.fstat(fd)
            if (
                not stat.S_ISREG(st.st_mode)
                or st.st_uid != os.getuid()
                or st.st_size <= 0
                or st.st_size > MAX_ARTWORK_BYTES
            ):
                os.close(fd)
                fd = None
                continue
            with os.fdopen(fd, "rb") as f:
                fd = None
                data = f.read(MAX_ARTWORK_BYTES + 1)
                if len(data) <= MAX_ARTWORK_BYTES and validate_image(data) == ext:
                    try:
                        os.utime(f.fileno())
                    except OSError:
                        pass
                    return pathlib.Path(posters_dir, fname).as_uri()
            try:
                os.unlink(fname, dir_fd=pfd)
            except OSError:
                pass
        except FileNotFoundError:
            continue
        except OSError:
            if fd is not None:
                os.close(fd)
            continue
    return None


def _prune_posters(pfd, keep_name):
    """Keep at most MAX_CACHED_POSTERS regular poster files in pfd."""
    try:
        entries = []
        for name in os.listdir(pfd):
            if name == keep_name or name.startswith("."):
                continue
            try:
                st = os.lstat(name, dir_fd=pfd)
            except OSError:
                continue
            if stat.S_ISREG(st.st_mode):
                entries.append((st.st_mtime, name))
        excess = len(entries) + 1 - MAX_CACHED_POSTERS
        if excess > 0:
            entries.sort()
            for _, name in entries[:excess]:
                try:
                    os.unlink(name, dir_fd=pfd)
                except OSError:
                    pass
    except OSError:
        pass


class PosterBudget:
    """Bounds uncached artwork requests in both count and total elapsed time
    across a single poll, while reusing the verified cache directory descriptor
    and deduplicating repeated (item_id, tag) targets.

    Cached posters already on disk are served without consuming network fetch
    slots or being blocked when the network budget is exhausted.
    """

    def __init__(
        self,
        max_fetches=MAX_ARTWORK_FETCHES_PER_POLL,
        budget_sec=ARTWORK_POLL_BUDGET_SEC,
    ):
        self.max_fetches = max(0, int(max_fetches))
        self.budget_sec = max(0.0, float(budget_sec))
        self.deadline = time.monotonic() + self.budget_sec
        self.fetches = 0
        self._seen = {}
        self._pfd = None
        self._posters_dir = None
        self._cached_names = None
        self._dir_failed = False

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()
        return False

    def close(self):
        if self._pfd is not None:
            try:
                os.close(self._pfd)
            except OSError:
                pass
            self._pfd = None
        self._posters_dir = None
        self._cached_names = None

    def _ensure_dir(self):
        if self._dir_failed:
            return None, None
        if self._pfd is None:
            try:
                self._pfd, self._posters_dir = _posters_dir_fd()
                try:
                    self._cached_names = set(os.listdir(self._pfd))
                except OSError:
                    self._cached_names = None
            except Exception:
                self._dir_failed = True
                return None, None
        return self._pfd, self._posters_dir


def _fetch_artwork_bytes(which, url, deadline=None):
    _validate_url(which, url)
    default_timeout = ARTWORK_LAN_TIMEOUT if which == "lan" else ARTWORK_PUBLIC_TIMEOUT
    now = time.monotonic()
    eff_deadline = (
        now + default_timeout
        if deadline is None
        else min(float(deadline), now + default_timeout)
    )
    rem = _remaining(eff_deadline)
    # No Authorization header: Jellyfin serves /Items/<id>/Images/* unauthenticated,
    # and the token must never leave the authenticated API requests.
    req = urllib.request.Request(url, method="GET")
    with _deadline_opener(eff_deadline).open(req, timeout=rem) as r:
        if r.geturl() != url:
            raise EndpointRefused("redirected")
        ctype = (r.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
        if ctype and ctype not in _ALLOWED_IMAGE_CTYPES:
            raise EndpointRefused("unexpected artwork content-type")
        clen = r.headers.get("Content-Length")
        if clen is not None:
            try:
                if int(clen.strip()) > MAX_ARTWORK_BYTES:
                    raise EndpointRefused("artwork too large")
            except ValueError:
                pass
        chunks = []
        total = 0
        while total <= MAX_ARTWORK_BYTES:
            _remaining(eff_deadline)
            chunk = r.read(min(65536, MAX_ARTWORK_BYTES + 1 - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total == 0 or total > MAX_ARTWORK_BYTES:
            raise EndpointRefused(
                "artwork too large" if total > MAX_ARTWORK_BYTES else "empty artwork"
            )
        return b"".join(chunks)


def fetch_poster(which, base, item_id, tag, max_height=180, budget=None):
    """Fetch a poster through the byte-limited, deadline-bounded transport and
    return a local file:// URI to the verified image, or None if unavailable,
    rejected, or deferred by `budget`."""
    if not base or not isinstance(item_id, str) or not isinstance(tag, str):
        return None
    if not _SAFE_ID_RE.fullmatch(item_id) or not _SAFE_ID_RE.fullmatch(tag):
        return None
    try:
        mh = int(max_height)
    except (TypeError, ValueError):
        return None
    if not (1 <= mh <= MAX_IMAGE_DIM):
        return None

    clean_base = base.rstrip("/")
    url = "%s/Items/%s/Images/Primary?tag=%s&maxHeight=%d" % (
        clean_base, item_id, tag, mh
    )
    try:
        _validate_url(which, url)
    except EndpointRefused:
        return None

    seen_key = (which, clean_base, item_id, tag, mh)
    if budget is not None and seen_key in budget._seen:
        return budget._seen[seen_key]

    key = hashlib.sha256(("%s\0%s\0%d" % (item_id, tag, mh)).encode("utf-8")).hexdigest()[:32]
    pfd = None
    owns_pfd = budget is None
    tmp = None
    try:
        if budget is not None:
            pfd, posters_dir = budget._ensure_dir()
            if pfd is None:
                budget._seen[seen_key] = None
                return None
        else:
            pfd, posters_dir = _posters_dir_fd()

        if budget is None or budget._cached_names is None or any(
            ("%s.%s" % (key, ext)) in budget._cached_names for ext in _IMAGE_EXTS
        ):
            cached = _read_cached_poster(pfd, posters_dir, key)
        else:
            cached = None
        if cached:
            if budget is not None:
                budget._seen[seen_key] = cached
            return cached

        deadline = None
        if budget is not None:
            if budget.fetches >= budget.max_fetches or time.monotonic() >= budget.deadline:
                budget._seen[seen_key] = None
                return None
            budget.fetches += 1
            deadline = budget.deadline

        data = _fetch_artwork_bytes(which, url, deadline=deadline)
        ext = validate_image(data)
        if not ext:
            if budget is not None:
                budget._seen[seen_key] = None
            return None

        fname = "%s.%s" % (key, ext)
        tmp = ".%s.%s.tmp" % (fname, os.urandom(8).hex())
        fd = os.open(
            tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=pfd
        )
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, fname, src_dir_fd=pfd, dst_dir_fd=pfd)
        tmp = None
        _prune_posters(pfd, fname)
        if budget is not None and budget._cached_names is not None:
            budget._cached_names.add(fname)
        uri = pathlib.Path(posters_dir, fname).as_uri()
        if budget is not None:
            budget._seen[seen_key] = uri
        return uri
    except Exception:
        if budget is not None:
            budget._seen[seen_key] = None
        return None
    finally:
        if pfd is not None:
            if tmp is not None:
                try:
                    os.unlink(tmp, dir_fd=pfd)
                except OSError:
                    pass
            if owns_pfd:
                os.close(pfd)


def _call(which, base, token, path, method, timeout):
    url = base + path
    # `public_url` must always be HTTPS. Plain HTTP is allowed only for `url`
    # when the actual connected address is private or loopback, enforced here
    # for literal IPs and on the socket in _PrivateHTTPConnection for hostnames.
    _validate_url(which, url)
    deadline = time.monotonic() + float(timeout)
    rem = _remaining(deadline)
    req = urllib.request.Request(
        url,
        data=b"" if method == "POST" else None,
        headers={'Authorization': 'MediaBrowser Token="%s"' % token},
        method=method,
    )
    try:
        with _deadline_opener(deadline).open(req, timeout=rem) as r:
            if r.geturl() != url:
                raise EndpointRefused("redirected")
            chunks = []
            total = 0
            while total <= MAX_RESPONSE_BYTES:
                _remaining(deadline)
                chunk = r.read(min(65536, MAX_RESPONSE_BYTES + 1 - total))
                if not chunk:
                    break
                chunks.append(chunk)
                total += len(chunk)
            if total > MAX_RESPONSE_BYTES:
                raise EndpointRefused("response too large")
            raw = b"".join(chunks).decode("utf-8")
            return json.loads(raw) if raw.strip() else None
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            raise AuthError("auth failed")
        raise


# Once an endpoint has answered in this process, every later call uses it
# directly, so a seek (one GET, one POST) pays the LAN timeout at most once.
_chosen = None


def request(cfg, path, method="GET"):
    """Call Jellyfin, preferring the LAN address and falling back to the public one.

    The endpoint choice is persisted because these scripts run as a fresh process
    per poll: with no memory, every poll away from home would pay the LAN timeout
    before falling back.
    """
    global _chosen
    if _chosen:
        return _call(_chosen[0], _chosen[1], cfg["token"], path, method, _chosen[2])

    lan, public = cfg["url"], cfg["public_url"]
    state = _load_json(ENDPOINT_FILE, {})
    on_public = state.get("which") == "public"
    fresh = (time.time() - float(state.get("since") or 0)) < PUBLIC_STICKY_SEC

    if on_public and fresh and public:
        order = [("public", public, PUBLIC_TIMEOUT)]
    else:
        order = ([("lan", lan, LAN_TIMEOUT)] if lan else []) + \
                ([("public", public, PUBLIC_TIMEOUT)] if public else [])

    last = None
    for which, base, tmo in order:
        try:
            result = _call(which, base, cfg["token"], path, method, tmo)
            _chosen = (which, base, tmo)
            if which != state.get("which") or which == "public":
                _save_json(ENDPOINT_FILE, {"which": which, "since": time.time()})
            return result
        except AuthError:
            raise      # not an endpoint problem; do not hammer the public edge with it
        except Exception as e:
            last = e

    # A sticky public choice can go stale (came home, wifi changed). One retry of
    # the full order beats staying wedged on an endpoint that is gone.
    if on_public and fresh and lan:
        _save_json(ENDPOINT_FILE, {})
        return request(cfg, path, method)

    raise last or RuntimeError("no endpoint configured")


def current_endpoint():
    if _chosen:
        return _chosen[0], _chosen[1]
    which = _load_json(ENDPOINT_FILE, {}).get("which") or "lan"
    return which, None


# ---- script entry points, for backend.sh --------------------------------------

def _fail(msg):
    print(json.dumps({"ok": False, "error": msg, "streams": []}, separators=(",", ":")))
    return 1


def _main(argv):
    mode = argv[0] if argv else ""
    if mode == "config":
        try:
            cfg = load_config()
        except ValueError:
            return 1
        for k in ("url", "token", "web_base", "public_url"):
            print(cfg[k])
        return 0

    if mode == "sessions":
        try:
            cfg = load_config()
        except ValueError as e:
            return _fail(str(e))
        if not cfg["url"] or not cfg["token"]:
            return _fail("bad config")
        try:
            sessions = request(cfg, "/Sessions")
        except AuthError:
            return _fail("auth failed")
        except EndpointRefused as e:
            return _fail(str(e))
        except urllib.error.HTTPError as e:
            return _fail("http %d" % e.code)
        except Exception:
            return _fail("unreachable")
        which, base = current_endpoint()
        # Three lines: which endpoint answered, its base (so posters come from
        # the address that is actually reachable), then the raw response for
        # flatten.py. None of the first two can contain a newline.
        print(which)
        print(base)
        print(json.dumps(sessions if sessions is not None else []))
        return 0

    return _fail("usage: jellyfin.py config|sessions")


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))
