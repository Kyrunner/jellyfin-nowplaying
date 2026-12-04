#!/usr/bin/env python3
"""Shared Jellyfin plumbing: config, and one request path with endpoint failover.

Two addresses. `url` is the primary endpoint and is always tried first;
`public_url` is reached only when the primary one fails, so the widget keeps
working away from home without dragging an all-day poll across a public edge
while on the primary path. Plain `http://` is permitted ONLY for loopback
addresses (`127.0.0.0/8`, `::1`, `::ffff:127.0.0.0/104`); all non-loopback
`url` and `public_url` endpoints require verified `https://` so automatic
re-probes never send the API token over plaintext HTTP on untrusted networks.

As a script:
    jellyfin.py config            print url / web_base / public_url (never token)
    jellyfin.py sessions          print the chosen endpoint name, its base, then /Sessions
    jellyfin.py artwork <json>    fetch and sanitize uncached posters asynchronously

The token is read from the config file path, never taken from argv and never
printed to stdout, so it stays out of `ps` and logs.
"""

import hashlib
import http.client
import io
import ipaddress
import json
import math
import os
import pathlib
import re
import select
import socket
import ssl
import stat
import struct
import sys
import threading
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
# enough that coming home restores the primary path without intervention.
PUBLIC_STICKY_SEC = 600
LAN_TIMEOUT = 2.5
PUBLIC_TIMEOUT = 10
# Artwork requests run asynchronously in a separate worker and are strictly
# bounded both per request and across a batch.
ARTWORK_LAN_TIMEOUT = 1.5
ARTWORK_PUBLIC_TIMEOUT = 2.0
ARTWORK_POLL_BUDGET_SEC = 2.0
MAX_ARTWORK_FETCHES_PER_POLL = 4
MAX_ARTWORK_TARGETS = 25

# Cap local config and state files before parsing.
MAX_CONFIG_BYTES = 64 * 1024
MAX_STATE_BYTES = 64 * 1024

# A reply is read up to this many bytes and no further. /Sessions for a busy
# server is tens of KB; anything past this is not Jellyfin answering us.
MAX_RESPONSE_BYTES = 4 * 1024 * 1024

# Poster thumbnails are requested at maxHeight=180 (~10-40 KB). Cap both the
# network transfer and the decoded image dimensions so a misbehaving server
# cannot exhaust memory or disk, and bound the on-disk poster cache.
MAX_ARTWORK_BYTES = 1 * 1024 * 1024
MAX_IMAGE_DIM = 2048
MAX_IMAGE_PIXELS = 4_194_304
MAX_CACHED_POSTERS = 32
STALE_TMP_AGE_SEC = 60

_SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
_SAFE_RETRY_METHODS = frozenset({"GET", "HEAD"})
_IMAGE_EXTS = ("jpg", "png", "webp", "gif")
_ALLOWED_IMAGE_CTYPES = frozenset({
    "image/jpeg",
    "image/jpg",
    "image/png",
    "image/webp",
    "image/gif",
    "application/octet-stream",
})

_PNG_VALID_DEPTHS = {
    0: (1, 2, 4, 8, 16),
    2: (8, 16),
    3: (1, 2, 4, 8),
    4: (8, 16),
    6: (8, 16),
}
_PNG_SAMPLES_PER_PIXEL = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
_PNG_ADAM7_PASSES = (
    (0, 0, 8, 8),
    (4, 0, 8, 8),
    (0, 4, 4, 8),
    (2, 0, 4, 4),
    (0, 2, 2, 4),
    (1, 0, 2, 2),
    (0, 1, 1, 2),
)


class AuthError(Exception):
    """Bad credentials. Deliberately never triggers endpoint failover: retrying a
    wrong token against a public edge is how you get banned by your own rate
    limiter."""


class EndpointRefused(Exception):
    """The endpoint is not one the token may be sent to, or its reply is not one we
    will parse. The message is what the widget shows."""


# Plain HTTP is permitted ONLY for loopback addresses (127.0.0.0/8, ::1, and
# IPv4-mapped ::ffff:127.0.0.0/104). All non-loopback targets require HTTPS so
# automatic re-probes can never send the API token in cleartext on overlapping
# RFC 1918 networks.
_LOOPBACK_NETS = (
    ipaddress.ip_network("127.0.0.0/8"),
    ipaddress.ip_network("::1/128"),
)

_HTTP_LOOPBACK_MSG = "url must be https unless it is a loopback address"


def _has_ctrl(s):
    return any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in s)


def _is_loopback_ip(addr):
    """True when addr is a loopback IP (127.0.0.0/8, ::1, or ::ffff:127.0.0.0/104)."""
    try:
        ip = ipaddress.ip_address(addr.split("%", 1)[0]) if isinstance(addr, str) else addr
    except ValueError:
        return False
    if getattr(ip, "ipv4_mapped", None) is not None:
        ip = ip.ipv4_mapped
    return any(ip.version == net.version and ip in net for net in _LOOPBACK_NETS)


def _is_literal_ip(host):
    if not isinstance(host, str) or not host:
        return False
    try:
        ipaddress.ip_address(host.split("%", 1)[0])
        return True
    except ValueError:
        return False


def _is_loopback_host_literal(host):
    if not isinstance(host, str) or not host:
        return False
    if host.lower() == "localhost":
        return True
    return _is_loopback_ip(host)


def _remaining(deadline):
    """Seconds remaining until monotonic `deadline`, or TimeoutError if elapsed."""
    rem = deadline - time.monotonic()
    if rem <= 0:
        raise TimeoutError("request deadline exceeded")
    return rem


def _resolve_with_deadline(host, port, deadline):
    """Resolve (host, port) within monotonic `deadline`.

    Literal IP addresses take the non-blocking AI_NUMERICHOST fast-path without
    spawning a thread. Hostname lookups run on a daemon thread joined against
    the remaining wall-clock deadline so a stalled stub resolver cannot wedge
    the worker past its budget.
    """
    if _is_literal_ip(host):
        if deadline is not None:
            _remaining(deadline)
        return socket.getaddrinfo(
            host, port, 0, socket.SOCK_STREAM, 0, socket.AI_NUMERICHOST
        )

    if deadline is None:
        return socket.getaddrinfo(host, port, 0, socket.SOCK_STREAM)

    rem = _remaining(deadline)
    box = {}

    def _worker():
        try:
            box["infos"] = socket.getaddrinfo(host, port, 0, socket.SOCK_STREAM)
        except BaseException as exc:
            box["err"] = exc

    t = threading.Thread(target=_worker, daemon=True)
    t.start()
    t.join(timeout=rem)
    if t.is_alive() or ("infos" not in box and "err" not in box):
        raise TimeoutError("dns deadline exceeded")
    if "err" in box:
        raise box["err"]
    return box["infos"]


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

    def __init__(self, sock, deadline, tx_state=None):
        self._sock = sock
        self._deadline = deadline
        self._tx_state = tx_state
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
        if self._tx_state is not None:
            self._tx_state["sent"] = True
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


class _LoopbackHTTPConnection(http.client.HTTPConnection):
    """Plain HTTP connection restricted strictly to loopback IP addresses.

    Resolves the host once within the deadline, requires every returned IP to
    be loopback, connects directly to that verified sockaddr (eliminating
    DNS-rebinding TOCTOU), and checks getpeername() before returning so the API
    token is never written to a non-loopback peer in cleartext.
    """

    _deadline = None
    _tx_state = None

    def send(self, data):
        if self.sock is None:
            if self.auto_open:
                self.connect()
            else:
                raise http.client.NotConnected()
        if self._deadline is not None:
            _remaining(self._deadline)
        if self._tx_state is not None:
            self._tx_state["sent"] = True
        return super().send(data)

    def connect(self):
        if self._tunnel_host:
            raise EndpointRefused("proxy tunnel is not allowed")
        infos = _resolve_with_deadline(self.host, self.port, self._deadline)
        if not infos or not all(_is_loopback_ip(info[4][0]) for info in infos):
            raise EndpointRefused(_HTTP_LOOPBACK_MSG)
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
                if not _is_loopback_ip(sock.getpeername()[0]):
                    raise EndpointRefused(_HTTP_LOOPBACK_MSG)
                try:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                except OSError:
                    pass
                self.sock = (
                    _DeadlineSocket(sock, self._deadline, self._tx_state)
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
        raise EndpointRefused(_HTTP_LOOPBACK_MSG)


class _DeadlineHTTPSConnection(http.client.HTTPSConnection):
    """HTTPS connection enforcing a shared monotonic deadline across DNS, TCP
    connect, non-blocking TLS handshake, and all reads/writes."""

    _deadline = None
    _tx_state = None

    def send(self, data):
        if self.sock is None:
            if self.auto_open:
                self.connect()
            else:
                raise http.client.NotConnected()
        if self._deadline is not None:
            _remaining(self._deadline)
        if self._tx_state is not None:
            self._tx_state["sent"] = True
        return super().send(data)

    def connect(self):
        if self._tunnel_host:
            raise EndpointRefused("proxy tunnel is not allowed")
        deadline = self._deadline
        infos = _resolve_with_deadline(self.host, self.port, deadline)
        if not infos:
            raise OSError("getaddrinfo returns an empty list")
        sock = None
        last_err = None
        for af, socktype, proto, _canonname, sockaddr in infos:
            s = None
            try:
                s = socket.socket(af, socktype, proto)
                if deadline is not None:
                    s.settimeout(_remaining(deadline))
                elif self.timeout is not socket._GLOBAL_DEFAULT_TIMEOUT:
                    s.settimeout(self.timeout)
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
                if deadline is not None and time.monotonic() >= deadline:
                    raise TimeoutError("request deadline exceeded") from e
        if sock is None:
            raise last_err or OSError("unable to connect")

        tls_sock = None
        try:
            tls_sock = self._context.wrap_socket(
                sock,
                server_hostname=self.host,
                do_handshake_on_connect=False,
            )
            if deadline is not None:
                tls_sock.setblocking(False)
                while True:
                    _remaining(deadline)
                    try:
                        tls_sock.do_handshake()
                        break
                    except ssl.SSLWantReadError:
                        r, _, _ = select.select([tls_sock], [], [], _remaining(deadline))
                        if not r:
                            raise TimeoutError("tls handshake deadline exceeded")
                    except ssl.SSLWantWriteError:
                        _, w, _ = select.select([], [tls_sock], [], _remaining(deadline))
                        if not w:
                            raise TimeoutError("tls handshake deadline exceeded")
                tls_sock.settimeout(_remaining(deadline))
                self.sock = _DeadlineSocket(tls_sock, deadline, self._tx_state)
            else:
                tls_sock.do_handshake()
                self.sock = tls_sock
        except Exception:
            target = tls_sock if tls_sock is not None else sock
            try:
                target.close()
            except OSError:
                pass
            self.sock = None
            raise


class _NoRedirects(urllib.request.HTTPRedirectHandler):
    """urllib copies request headers onto a redirected request, so following a 3xx
    would replay the Authorization header to wherever Location points. Returning
    None makes the redirect surface as an HTTPError instead."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _deadline_opener(deadline, tx_state=None):
    """Build a urllib opener whose HTTP and HTTPS connections enforce the
    loopback-only plain-HTTP boundary, refuse redirects, reject ambient proxies,
    and abort DNS/TCP/TLS/IO once monotonic `deadline` has elapsed."""

    class _HTTPConn(_LoopbackHTTPConnection):
        _deadline = deadline
        _tx_state = tx_state

    class _HTTPSConn(_DeadlineHTTPSConnection):
        _deadline = deadline
        _tx_state = tx_state

    class _HTTPHandler(urllib.request.HTTPHandler):
        def http_open(self, req):
            if req.has_proxy():
                raise EndpointRefused("proxy is not allowed")
            return self.do_open(_HTTPConn, req)

    class _HTTPSHandler(urllib.request.HTTPSHandler):
        def https_open(self, req):
            if req.has_proxy():
                raise EndpointRefused("proxy is not allowed")
            return self.do_open(_HTTPSConn, req, context=self._context)

    return urllib.request.build_opener(
        urllib.request.ProxyHandler({}), _HTTPHandler, _HTTPSHandler, _NoRedirects
    )


def _validate_url(which, url):
    if not isinstance(url, str) or not url or _has_ctrl(url):
        raise EndpointRefused(
            "public_url must be https" if which != "lan" else _HTTP_LOOPBACK_MSG
        )
    try:
        parts = urllib.parse.urlsplit(url)
        port = parts.port
    except ValueError:
        raise EndpointRefused(
            "public_url must be https" if which != "lan" else _HTTP_LOOPBACK_MSG
        )
    if parts.username is not None or parts.password is not None:
        raise EndpointRefused("credentials in url are not allowed")
    if port is not None and not (1 <= port <= 65535):
        raise EndpointRefused("invalid port")
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise EndpointRefused(
            "public_url must be https" if which != "lan" else _HTTP_LOOPBACK_MSG
        )
    if which != "lan" and parts.scheme != "https":
        raise EndpointRefused("public_url must be https")
    if parts.scheme == "http":
        if _is_literal_ip(parts.hostname) and not _is_loopback_ip(parts.hostname):
            raise EndpointRefused(_HTTP_LOOPBACK_MSG)


def _validate_config_url(val):
    if not val:
        return
    if _has_ctrl(val):
        raise ValueError("bad config")
    try:
        parts = urllib.parse.urlsplit(val)
        port = parts.port
    except ValueError:
        raise ValueError("bad config")
    if parts.username is not None or parts.password is not None:
        raise ValueError("bad config")
    if parts.query or parts.fragment:
        raise ValueError("bad config")
    if port is not None and not (1 <= port <= 65535):
        raise ValueError("bad config")


def _cfg_str(c, key):
    val = c.get(key)
    if val is None:
        return ""
    if not isinstance(val, str):
        raise ValueError("bad config")
    return val.strip()


def load_config():
    """-> dict with url, token, web_base, public_url. Raises ValueError with the
    fault name backend.sh reports ("not configured" / "bad config")."""
    fd = None
    try:
        fd = os.open(CONFIG, os.O_RDONLY | os.O_NONBLOCK)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_CONFIG_BYTES:
            raise ValueError("bad config")
        with os.fdopen(fd, "rb") as fh:
            fd = None
            raw = fh.read(MAX_CONFIG_BYTES + 1)
        if len(raw) > MAX_CONFIG_BYTES:
            raise ValueError("bad config")
        c = json.loads(raw.decode("utf-8"))
    except FileNotFoundError:
        raise ValueError("not configured")
    except ValueError:
        raise ValueError("bad config")
    except Exception:
        raise ValueError("bad config")
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass

    if not isinstance(c, dict):
        raise ValueError("bad config")

    url = _cfg_str(c, "url").rstrip("/")
    # Stripped because a key pasted from Jellyfin's dashboard often carries a
    # trailing newline, which the server rejects as an invalid token.
    token = _cfg_str(c, "token")
    if _has_ctrl(token) or '"' in token:
        raise ValueError("bad config")

    # web_base is for BROWSER links; it falls back to url when unset.
    web_base = _cfg_str(c, "web_base").rstrip("/") or url
    # public_url is the API fallback. It defaults to web_base because the public
    # web UI is the same Jellyfin and serves the API too. An explicit "" opts out.
    if "public_url" in c:
        public_url = _cfg_str(c, "public_url").rstrip("/")
    else:
        public_url = web_base
    if public_url == url:
        public_url = ""   # the same address twice is not a fallback

    for u in (url, web_base, public_url):
        _validate_config_url(u)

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


def _state_dir_fd(create=True):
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
            nfd = _open_dir_at(fd, name, create=create)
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
    fd = None
    try:
        dfd = _state_dir_fd(create=False)
        fd = os.open(
            os.path.basename(path),
            os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
            dir_fd=dfd,
        )
        st = os.fstat(fd)
        if (
            not stat.S_ISREG(st.st_mode)
            or st.st_uid != os.getuid()
            or st.st_size <= 0
            or st.st_size > MAX_STATE_BYTES
        ):
            return default
        with os.fdopen(fd, "rb") as f:
            fd = None
            raw = f.read(MAX_STATE_BYTES + 1)
        if len(raw) > MAX_STATE_BYTES:
            return default
        return json.loads(raw.decode("utf-8"))
    except Exception:
        return default
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass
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
        dfd = _state_dir_fd(create=True)
        tmp = ".%s.%s.tmp" % (name, os.urandom(8).hex())
        fd = os.open(
            tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd
        )
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, allow_nan=False)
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


def _png_expected_size(width, height, color_type, bit_depth, interlace):
    bpp = _PNG_SAMPLES_PER_PIXEL[color_type] * bit_depth
    if interlace == 0:
        return height * (1 + (width * bpp + 7) // 8)
    total = 0
    for x0, y0, dx, dy in _PNG_ADAM7_PASSES:
        if width > x0 and height > y0:
            pw = (width - x0 + dx - 1) // dx
            ph = (height - y0 + dy - 1) // dy
            total += ph * (1 + (pw * bpp + 7) // 8)
    return total


def _sanitize_png(data):
    """Verify CRCs on all chunks, validate IHDR/PLTE/tRNS/contiguous IDAT,
    stream-decompress IDAT verifying exact scanline size and zlib EOF, reject
    APNG and unknown critical chunks, and strip ALL ancillary chunks except
    validated optional tRNS."""
    n = len(data)
    if n < 45 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos = 8
    ihdr = None
    plte_entries = None
    saw_trns = False
    idat_state = 0  # 0=before, 1=in IDAT, 2=after IDAT
    idat_chunks = []
    saw_iend = False
    kept = [b"\x89PNG\r\n\x1a\n"]

    while pos + 12 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk_end = pos + 12 + length
        if chunk_end > n:
            return None
        chunk_data = data[pos + 8 : pos + 8 + length]
        crc = struct.unpack(">I", data[pos + 8 + length : chunk_end])[0]
        if (zlib.crc32(ctype + chunk_data) & 0xFFFFFFFF) != crc:
            return None
        raw_chunk = data[pos:chunk_end]

        if pos == 8:
            if ctype != b"IHDR" or length != 13:
                return None
            width, height, bit_depth, color_type, comp, filt, interlace = struct.unpack(
                ">IIBBBBB", chunk_data
            )
            if (
                comp != 0
                or filt != 0
                or interlace not in (0, 1)
                or color_type not in _PNG_VALID_DEPTHS
                or bit_depth not in _PNG_VALID_DEPTHS[color_type]
                or not _valid_dims(width, height)
            ):
                return None
            ihdr = (width, height, bit_depth, color_type, interlace)
            kept.append(raw_chunk)
        else:
            if ctype == b"IHDR":
                return None
            # Reject APNG animated chunks outright.
            if ctype in (b"acTL", b"fcTL", b"fdAT"):
                return None

            width, height, bit_depth, color_type, interlace = ihdr
            if ctype == b"PLTE":
                if idat_state != 0 or plte_entries is not None or saw_trns:
                    return None
                if color_type in (0, 4):
                    return None
                if length == 0 or (length % 3) != 0:
                    return None
                entries = length // 3
                max_entries = min(256, 1 << bit_depth) if color_type == 3 else 256
                if entries > max_entries:
                    return None
                plte_entries = entries
                kept.append(raw_chunk)
            elif ctype == b"tRNS":
                if idat_state != 0 or saw_trns:
                    return None
                if color_type in (4, 6):
                    return None
                if color_type == 0 and length != 2:
                    return None
                if color_type == 2 and length != 6:
                    return None
                if color_type == 3:
                    if plte_entries is None or not (1 <= length <= plte_entries):
                        return None
                saw_trns = True
                kept.append(raw_chunk)
            elif ctype == b"IDAT":
                if idat_state == 2:
                    return None
                idat_state = 1
                idat_chunks.append(chunk_data)
                kept.append(raw_chunk)
            elif ctype == b"IEND":
                if length != 0:
                    return None
                if idat_state == 1:
                    idat_state = 2
                saw_iend = True
                kept.append(raw_chunk)
                pos = chunk_end
                break
            else:
                if idat_state == 1:
                    idat_state = 2
                # Bit 5 of the first byte is 0 for critical chunks; unknown
                # critical chunks cannot be safely stripped.
                if (ctype[0] & 0x20) == 0:
                    return None
                # All other ancillary chunks (tEXt, zTXt, iTXt, eXIf, iCCP,
                # pHYs, tIME, bKGD, sRGB, gAMA, etc.) are stripped.
        pos = chunk_end

    if ihdr is None or not idat_chunks or not saw_iend or pos != n:
        return None
    width, height, bit_depth, color_type, interlace = ihdr
    if color_type == 3 and plte_entries is None:
        return None

    expected = _png_expected_size(width, height, color_type, bit_depth, interlace)
    try:
        d = zlib.decompressobj()
        total_out = 0
        for idat_chunk in idat_chunks:
            if d.eof:
                if idat_chunk:
                    return None
                continue
            buf = idat_chunk
            while buf:
                rem = expected + 1 - total_out
                if rem <= 0:
                    return None
                out = d.decompress(buf, min(65536, rem))
                total_out += len(out)
                if total_out > expected:
                    return None
                buf = d.unconsumed_tail
                if d.eof:
                    if buf or d.unused_data:
                        return None
                    break
        while not d.eof:
            rem = expected + 1 - total_out
            if rem <= 0:
                return None
            out = d.flush(min(65536, rem))
            total_out += len(out)
            if total_out > expected:
                return None
            if not out:
                break
        if not d.eof or d.unused_data or total_out != expected:
            return None
    except zlib.error:
        return None

    return b"".join(kept)


def _sanitize_jpeg(data):
    """Walk full JPEG stream SOI..EOI, validate single 8-bit SOF0/1/2 and
    <=16 SOS scans, reject DNL and trailing bytes, and strip ALL APP* and COM
    metadata segments."""
    n = len(data)
    if n < 4 or data[:2] != b"\xff\xd8":
        return None
    pos = 2
    sof_count = 0
    sos_count = 0
    out = [b"\xff\xd8"]

    while pos < n:
        if data[pos] != 0xFF:
            return None
        while pos < n and data[pos] == 0xFF:
            pos += 1
        if pos >= n:
            return None
        marker = data[pos]
        pos += 1

        if marker == 0xD9:  # EOI
            if pos != n or sof_count != 1 or not (1 <= sos_count <= 16):
                return None
            out.append(b"\xff\xd9")
            return b"".join(out)

        # Stuffed zero, nested SOI, DNL, or bare restart/TEM outside scan.
        if marker in (0x00, 0x01, 0xD8, 0xDC) or (0xD0 <= marker <= 0xD7):
            return None

        if pos + 2 > n:
            return None
        seg_len = struct.unpack(">H", data[pos : pos + 2])[0]
        if seg_len < 2 or pos + seg_len > n:
            return None
        seg_body = data[pos + 2 : pos + seg_len]
        seg_end = pos + seg_len

        # Strip ALL APP0..APP15 (0xE0..0xEF) and COM (0xFE) metadata segments.
        if (0xE0 <= marker <= 0xEF) or marker == 0xFE:
            pos = seg_end
            continue

        if marker in (0xC0, 0xC1, 0xC2):  # SOF0, SOF1, SOF2
            sof_count += 1
            if sof_count > 1 or len(seg_body) < 6:
                return None
            precision, height, width, comps = struct.unpack(">BHHB", seg_body[:6])
            if (
                precision != 8
                or comps not in (1, 3, 4)
                or len(seg_body) != 6 + 3 * comps
                or not _valid_dims(width, height)
            ):
                return None
            out.append(bytes([0xFF, marker]) + data[pos:seg_end])
            pos = seg_end
            continue

        # Reject lossless/arithmetic/differential SOF and DAC/DNL/unknown markers.
        if marker in (0xDB, 0xC4, 0xDD):  # DQT, DHT, DRI
            if marker == 0xDD and len(seg_body) != 2:
                return None
            out.append(bytes([0xFF, marker]) + data[pos:seg_end])
            pos = seg_end
            continue

        if marker == 0xDA:  # SOS
            if sof_count != 1:
                return None
            sos_count += 1
            if sos_count > 16 or len(seg_body) < 4:
                return None
            ns = seg_body[0]
            if not (1 <= ns <= 4) or len(seg_body) != 1 + 2 * ns + 3:
                return None
            out.append(bytes([0xFF, marker]) + data[pos:seg_end])
            # Walk entropy-coded segment handling FF 00 stuffing and FF D0-D7 restarts.
            scan_pos = seg_end
            found_next = False
            while scan_pos < n:
                idx = data.find(b"\xff", scan_pos)
                if idx < 0 or idx + 1 >= n:
                    return None
                nxt = data[idx + 1]
                if nxt == 0x00:
                    scan_pos = idx + 2
                    continue
                j = idx + 1
                while j < n and data[j] == 0xFF:
                    j += 1
                if j >= n:
                    return None
                m2 = data[j]
                if 0xD0 <= m2 <= 0xD7:
                    scan_pos = j + 1
                    continue
                if m2 == 0x00:
                    return None
                out.append(data[seg_end:idx])
                pos = idx
                found_next = True
                break
            if not found_next:
                return None
            continue

        return None

    return None


def _webp_chunk(cid, payload):
    pad = b"\x00" if (len(payload) & 1) else b""
    return cid + struct.pack("<I", len(payload)) + payload + pad


def _sanitize_webp(data):
    """Validate exact RIFF length, reject animated WebP, validate VP8/VP8L
    bitstream dimensions, strip ICCP/EXIF/XMP/unknown chunks, and rebuild a
    clean RIFF container."""
    n = len(data)
    if n < 20 or data[:4] != b"RIFF" or data[8:12] != b"WEBP":
        return None
    riff_size = struct.unpack("<I", data[4:8])[0]
    if riff_size < 12 or riff_size + 8 != n:
        return None

    pos = 12
    vp8x_dims = None
    vp8x_alpha = False
    alph_payload = None
    vp8_payload = None
    vp8l_payload = None
    img_dims = None
    first = True

    while pos < n:
        if pos + 8 > n:
            return None
        cid = data[pos : pos + 4]
        csize = struct.unpack("<I", data[pos + 4 : pos + 8])[0]
        data_start = pos + 8
        data_end = data_start + csize
        pad_end = data_end + (csize & 1)
        if pad_end > n:
            return None
        if (csize & 1) and data[data_end] != 0:
            return None
        payload = data[data_start:data_end]

        if cid in (b"ANIM", b"ANMF"):
            return None
        if cid == b"VP8X":
            if not first or csize != 10:
                return None
            flags = payload[0]
            if flags & 0x02:  # Animation flag
                return None
            w = (payload[4] | (payload[5] << 8) | (payload[6] << 16)) + 1
            h = (payload[7] | (payload[8] << 8) | (payload[9] << 16)) + 1
            if not _valid_dims(w, h):
                return None
            vp8x_dims = (w, h)
            vp8x_alpha = bool(flags & 0x10)
        elif cid == b"ALPH":
            if vp8x_dims is None or not vp8x_alpha or alph_payload is not None or csize < 1:
                return None
            if vp8_payload is not None or vp8l_payload is not None:
                return None
            alph_payload = payload
        elif cid == b"VP8 ":
            if vp8_payload is not None or vp8l_payload is not None or csize < 10:
                return None
            if (payload[0] & 1) != 0 or payload[3:6] != b"\x9d\x01\x2a":
                return None
            w = struct.unpack("<H", payload[6:8])[0] & 0x3FFF
            h = struct.unpack("<H", payload[8:10])[0] & 0x3FFF
            if not _valid_dims(w, h):
                return None
            if vp8x_dims is not None and vp8x_dims != (w, h):
                return None
            vp8_payload = payload
            img_dims = (w, h)
        elif cid == b"VP8L":
            if vp8_payload is not None or vp8l_payload is not None or alph_payload is not None:
                return None
            if csize < 5 or payload[0] != 0x2F:
                return None
            bits = struct.unpack("<I", payload[1:5])[0]
            w = (bits & 0x3FFF) + 1
            h = ((bits >> 14) & 0x3FFF) + 1
            if not _valid_dims(w, h):
                return None
            if vp8x_dims is not None and vp8x_dims != (w, h):
                return None
            vp8l_payload = payload
            img_dims = (w, h)
        else:
            # Strip ICCP, EXIF, XMP , and any unknown chunks.
            pass

        first = False
        pos = pad_end

    if img_dims is None:
        return None
    if alph_payload is not None:
        if vp8_payload is None:
            return None
        w, h = img_dims
        vp8x_clean = bytes([0x10, 0, 0, 0]) + (w - 1).to_bytes(3, "little") + (h - 1).to_bytes(3, "little")
        body = (
            b"WEBP"
            + _webp_chunk(b"VP8X", vp8x_clean)
            + _webp_chunk(b"ALPH", alph_payload)
            + _webp_chunk(b"VP8 ", vp8_payload)
        )
    elif vp8_payload is not None:
        body = b"WEBP" + _webp_chunk(b"VP8 ", vp8_payload)
    else:
        body = b"WEBP" + _webp_chunk(b"VP8L", vp8l_payload)
    return b"RIFF" + struct.pack("<I", len(body)) + body


def _gif_skip_subblocks(data, pos):
    n = len(data)
    while pos < n:
        sz = data[pos]
        pos += 1
        if sz == 0:
            return pos
        if pos + sz > n:
            return None
        pos += sz
    return None


def _sanitize_gif(data):
    """Reject multi-frame GIFs, validate dimensions and LZW minimum code size,
    strip Comment/Application/PlainText extensions (keeping only an optional 4B
    GCE before the single frame), and require 0x3B trailer with no trailing bytes."""
    n = len(data)
    if n < 14 or data[:6] not in (b"GIF87a", b"GIF89a"):
        return None
    screen_w, screen_h, packed = struct.unpack("<HHB", data[6:11])
    if not _valid_dims(screen_w, screen_h):
        return None
    pos = 13
    if packed & 0x80:
        gct_size = 3 * (1 << ((packed & 0x07) + 1))
        if pos + gct_size > n:
            return None
        pos += gct_size

    out = [data[:pos]]
    frame_count = 0
    pending_gce = None

    while pos < n:
        intro = data[pos]
        if intro == 0x3B:  # Trailer
            if pos + 1 != n or frame_count != 1:
                return None
            out.append(b"\x3b")
            return b"".join(out)

        if intro == 0x21:  # Extension
            if pos + 2 > n:
                return None
            label = data[pos + 1]
            if label == 0xF9:  # Graphic Control Extension (4 bytes)
                if pos + 8 > n or data[pos + 2] != 4 or data[pos + 7] != 0x00:
                    return None
                if frame_count == 0 and pending_gce is None:
                    pending_gce = data[pos : pos + 8]
                pos += 8
            elif label in (0xFE, 0xFF, 0x01):  # Comment / Application / PlainText -> strip
                end = _gif_skip_subblocks(data, pos + 2)
                if end is None:
                    return None
                pos = end
            else:
                return None
        elif intro == 0x2C:  # Image Descriptor
            frame_count += 1
            if frame_count > 1:
                return None
            if pos + 10 > n:
                return None
            img_start = pos
            left, top, iw, ih, ipacked = struct.unpack("<HHHHB", data[pos + 1 : pos + 10])
            if not _valid_dims(iw, ih) or left + iw > screen_w or top + ih > screen_h:
                return None
            pos += 10
            if ipacked & 0x80:
                lct_size = 3 * (1 << ((ipacked & 0x07) + 1))
                if pos + lct_size > n:
                    return None
                pos += lct_size
            if pos >= n:
                return None
            lzw_min = data[pos]
            if not (2 <= lzw_min <= 8):
                return None
            pos += 1
            end = _gif_skip_subblocks(data, pos)
            if end is None:
                return None
            if pending_gce is not None:
                out.append(pending_gce)
                pending_gce = None
            out.append(data[img_start:end])
            pos = end
        else:
            return None

    return None


def sanitize_image(data):
    """Validate and strip metadata from a raster image.

    Returns (ext, clean_bytes) where ext is one of ('jpg', 'png', 'webp', 'gif')
    and clean_bytes is the stripped, structurally verified image payload, or None
    if the payload is malformed, animated, oversized, or unsupported.
    """
    if not isinstance(data, (bytes, bytearray)) or not (0 < len(data) <= MAX_ARTWORK_BYTES):
        return None
    raw = bytes(data)
    if raw[:8] == b"\x89PNG\r\n\x1a\n":
        clean = _sanitize_png(raw)
        return ("png", clean) if clean is not None else None
    if raw[:2] == b"\xff\xd8":
        clean = _sanitize_jpeg(raw)
        return ("jpg", clean) if clean is not None else None
    if raw[:4] == b"RIFF" and raw[8:12] == b"WEBP":
        clean = _sanitize_webp(raw)
        return ("webp", clean) if clean is not None else None
    if raw[:6] in (b"GIF87a", b"GIF89a"):
        clean = _sanitize_gif(raw)
        return ("gif", clean) if clean is not None else None
    return None


def validate_image(data):
    """Return canonical image extension ('jpg', 'png', 'webp', 'gif') if data
    passes strict sanitization within size and dimension limits, else None."""
    res = sanitize_image(data)
    return res[0] if res is not None else None


def _posters_dir_fd(create=True):
    """Descriptor and absolute path for the verified local poster cache directory."""
    sfd = _state_dir_fd(create=create)
    pfd = None
    try:
        pfd = _open_dir_at(sfd, "posters", create=create)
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
            fd = os.open(fname, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=pfd)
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
                if len(data) <= MAX_ARTWORK_BYTES:
                    res = sanitize_image(data)
                    if res is not None and res[0] == ext and res[1] == data:
                        try:
                            os.utime(f.fileno())
                        except OSError:
                            pass
                        return pathlib.Path(posters_dir, fname).as_uri()
            # Evict corrupt or legacy unstripped cache files.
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
    """Keep at most MAX_CACHED_POSTERS regular poster files in pfd and remove
    stale temp files older than STALE_TMP_AGE_SEC."""
    try:
        now = time.time()
        entries = []
        for name in os.listdir(pfd):
            if name == keep_name:
                continue
            try:
                st = os.lstat(name, dir_fd=pfd)
            except OSError:
                continue
            if name.startswith("."):
                if (
                    name.endswith(".tmp")
                    and stat.S_ISREG(st.st_mode)
                    and (now - st.st_mtime) > STALE_TMP_AGE_SEC
                ):
                    try:
                        os.unlink(name, dir_fd=pfd)
                    except OSError:
                        pass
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
    across a batch, while reusing the verified cache directory descriptor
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

    def _ensure_dir(self, create=True):
        if self._dir_failed:
            return None, None
        if self._pfd is None:
            try:
                self._pfd, self._posters_dir = _posters_dir_fd(create=create)
                try:
                    self._cached_names = set(os.listdir(self._pfd))
                except OSError:
                    self._cached_names = None
            except FileNotFoundError:
                if create:
                    self._dir_failed = True
                return None, None
            except Exception:
                self._dir_failed = True
                return None, None
        return self._pfd, self._posters_dir


def _poster_key(item_id, tag, mh):
    return hashlib.sha256(("%s\0%s\0%d" % (item_id, tag, mh)).encode("utf-8")).hexdigest()[:32]


def lookup_cached_poster(item_id, tag, max_height=180, budget=None):
    """Look up a validated, sanitized poster in the local cache ONLY (zero
    network I/O). Returns a local file:/// URI or None."""
    if not isinstance(item_id, str) or not isinstance(tag, str):
        return None
    if not _SAFE_ID_RE.fullmatch(item_id) or not _SAFE_ID_RE.fullmatch(tag):
        return None
    try:
        mh = int(max_height)
    except (TypeError, ValueError):
        return None
    if not (1 <= mh <= MAX_IMAGE_DIM):
        return None

    key = _poster_key(item_id, tag, mh)
    pfd = None
    owns_pfd = budget is None
    try:
        if budget is not None:
            pfd, posters_dir = budget._ensure_dir(create=False)
            if pfd is None:
                return None
        else:
            pfd, posters_dir = _posters_dir_fd(create=False)

        if budget is None or budget._cached_names is None or any(
            ("%s.%s" % (key, ext)) in budget._cached_names for ext in _IMAGE_EXTS
        ):
            return _read_cached_poster(pfd, posters_dir, key)
        return None
    except Exception:
        return None
    finally:
        if owns_pfd and pfd is not None:
            os.close(pfd)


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
    try:
        with _deadline_opener(eff_deadline).open(req, timeout=rem) as r:
            if r.geturl() != url:
                raise EndpointRefused("redirected")
            status = getattr(r, "status", None)
            if status is None:
                status = r.getcode()
            if not (isinstance(status, int) and 200 <= status < 300):
                raise EndpointRefused("unexpected artwork status")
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
    except urllib.error.HTTPError as e:
        try:
            e.close()
        except Exception:
            pass
        raise
    except urllib.error.URLError as e:
        if isinstance(e.reason, TimeoutError):
            raise e.reason from None
        raise


def fetch_poster(which, base, item_id, tag, max_height=180, budget=None):
    """Fetch a poster through the byte-limited, deadline-bounded transport,
    sanitize and strip metadata, cache clean bytes atomically, and return a
    local file:/// URI or None if unavailable, rejected, or deferred."""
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

    key = _poster_key(item_id, tag, mh)
    pfd = None
    owns_pfd = budget is None
    tmp = None
    try:
        if budget is not None:
            pfd, posters_dir = budget._ensure_dir(create=True)
            if pfd is None:
                budget._seen[seen_key] = None
                return None
        else:
            pfd, posters_dir = _posters_dir_fd(create=True)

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
        sanitized = sanitize_image(data)
        if not sanitized:
            if budget is not None:
                budget._seen[seen_key] = None
            return None
        ext, clean_bytes = sanitized

        fname = "%s.%s" % (key, ext)
        tmp = ".%s.%s.tmp" % (fname, os.urandom(8).hex())
        fd = os.open(
            tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=pfd
        )
        with os.fdopen(fd, "wb") as f:
            f.write(clean_bytes)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, fname, src_dir_fd=pfd, dst_dir_fd=pfd)
        tmp = None
        # Remove sibling extensions for the same cache key.
        for other_ext in _IMAGE_EXTS:
            if other_ext != ext:
                sibling = "%s.%s" % (key, other_ext)
                try:
                    os.unlink(sibling, dir_fd=pfd)
                except OSError:
                    pass
                if budget is not None and budget._cached_names is not None:
                    budget._cached_names.discard(sibling)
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


def fetch_posters_batch(
    cfg,
    endpoint,
    targets,
    max_height=180,
    max_fetches=MAX_ARTWORK_FETCHES_PER_POLL,
    budget_sec=ARTWORK_POLL_BUDGET_SEC,
):
    """Fetch a bounded batch of posters against the configured endpoint.

    Returns {"ok": True, "error": None, "posters": {key: uri}, "failed": [key]}.
    Targets skipped because the batch fetch/time budget was already exhausted
    are omitted from `failed` so callers do not negative-cache them.
    """
    which = endpoint if endpoint in ("lan", "public") else current_endpoint()[0]
    if which == "public" and cfg.get("public_url"):
        base = cfg["public_url"]
    else:
        which = "lan"
        base = cfg.get("url") or ""

    posters = {}
    failed = []
    if not base or not isinstance(targets, list):
        return {"ok": True, "error": None, "posters": posters, "failed": failed}

    seen_keys = set()
    unique_targets = []
    for item in targets[:MAX_ARTWORK_TARGETS]:
        if not isinstance(item, dict):
            continue
        item_id = item.get("item_id")
        tag = item.get("tag")
        if not isinstance(item_id, str) or not isinstance(tag, str):
            continue
        if not _SAFE_ID_RE.fullmatch(item_id) or not _SAFE_ID_RE.fullmatch(tag):
            continue
        tkey = "%s:%s" % (item_id, tag)
        if tkey in seen_keys:
            continue
        seen_keys.add(tkey)
        unique_targets.append((tkey, item_id, tag))

    with PosterBudget(max_fetches=max_fetches, budget_sec=budget_sec) as budget:
        for tkey, item_id, tag in unique_targets:
            cached = lookup_cached_poster(item_id, tag, max_height=max_height, budget=budget)
            if cached:
                posters[tkey] = cached
                continue
            if budget.fetches >= budget.max_fetches or time.monotonic() >= budget.deadline:
                continue
            uri = fetch_poster(which, base, item_id, tag, max_height=max_height, budget=budget)
            if uri:
                posters[tkey] = uri
            else:
                failed.append(tkey)

    return {"ok": True, "error": None, "posters": posters, "failed": failed}


def _call(which, base, token, path, method, timeout, tx_state=None):
    url = base + path
    # `public_url` must always be HTTPS. Plain HTTP is allowed ONLY for
    # loopback addresses, enforced here for literal IPs and on the socket in
    # _LoopbackHTTPConnection for hostnames.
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
        with _deadline_opener(deadline, tx_state=tx_state).open(req, timeout=rem) as r:
            if r.geturl() != url:
                raise EndpointRefused("redirected")
            status = getattr(r, "status", None)
            if status is None:
                status = r.getcode()
            if not (isinstance(status, int) and 200 <= status < 300):
                raise EndpointRefused("unexpected status")
            clen = r.headers.get("Content-Length")
            if clen is not None:
                try:
                    if int(clen.strip()) > MAX_RESPONSE_BYTES:
                        raise EndpointRefused("response too large")
                except ValueError:
                    pass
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
        code = e.code
        try:
            e.close()
        except Exception:
            pass
        if code in (401, 403):
            raise AuthError("auth failed")
        raise
    except urllib.error.URLError as e:
        if isinstance(e.reason, TimeoutError):
            raise e.reason from None
        raise


# Once an endpoint has answered in this process, every later call uses it
# directly, so a seek (one GET, one POST) pays the primary timeout at most once.
_chosen = None


def request(cfg, path, method="GET"):
    """Call Jellyfin, preferring the primary address and falling back to the
    public one.

    The endpoint choice is persisted because these scripts run as a fresh process
    per poll: with no memory, every poll away from home would pay the primary
    timeout before falling back. Iteration is strictly non-recursive over at most
    two unique endpoints so an unwritable endpoint.json can never loop.

    Non-idempotent methods (anything other than GET/HEAD, such as control POSTs)
    only fail over when the first endpoint fails before any HTTP request bytes
    are transmitted (DNS, TCP connect, or TLS handshake). Once request bytes
    have been handed to the socket, a lost response, timeout, or HTTP error is
    raised without retrying on the alternate endpoint so one click cannot
    trigger a playback command twice on the same server.
    """
    global _chosen
    if _chosen:
        return _call(_chosen[0], _chosen[1], cfg["token"], path, method, _chosen[2])

    lan, public = cfg["url"], cfg["public_url"]
    raw_state = _load_json(ENDPOINT_FILE, {})
    state = raw_state if isinstance(raw_state, dict) else {}
    prev_which = state.get("which") if state.get("which") in ("lan", "public") else None
    raw_since = state.get("since")
    since_ok = (
        isinstance(raw_since, (int, float))
        and not isinstance(raw_since, bool)
        and math.isfinite(raw_since)
    )
    now = time.time()
    fresh = since_ok and (0.0 <= (now - float(raw_since)) < PUBLIC_STICKY_SEC)
    on_public = (prev_which == "public") and fresh and bool(public)

    order = []
    if on_public:
        order.append(("public", public, PUBLIC_TIMEOUT))
        if lan and lan != public:
            order.append(("lan", lan, LAN_TIMEOUT))
    else:
        if lan:
            order.append(("lan", lan, LAN_TIMEOUT))
        if public and public != lan:
            order.append(("public", public, PUBLIC_TIMEOUT))

    safe_after_send = isinstance(method, str) and method.upper() in _SAFE_RETRY_METHODS
    last = None
    for which, base, tmo in order:
        tx_state = {"sent": False}
        try:
            result = _call(which, base, cfg["token"], path, method, tmo, tx_state=tx_state)
            _chosen = (which, base, tmo)
            if which != prev_which or (which == "public" and not fresh):
                _save_json(ENDPOINT_FILE, {"which": which, "since": time.time()})
            return result
        except (AuthError, EndpointRefused):
            raise
        except Exception as e:
            if not safe_after_send and (tx_state["sent"] or isinstance(e, urllib.error.HTTPError)):
                raise
            last = e

    if on_public:
        _save_json(ENDPOINT_FILE, {})

    raise last or RuntimeError("no endpoint configured")


def current_endpoint():
    if _chosen:
        return _chosen[0], _chosen[1]
    raw_state = _load_json(ENDPOINT_FILE, {})
    state = raw_state if isinstance(raw_state, dict) else {}
    which = state.get("which")
    if which not in ("lan", "public"):
        which = "lan"
    return which, None


# ---- script entry points, for backend.sh --------------------------------------

def _fail(msg):
    print(json.dumps({"ok": False, "error": msg, "streams": []}, separators=(",", ":"), allow_nan=False))
    return 1


def _main(argv):
    mode = argv[0] if argv else ""
    if mode == "config":
        try:
            cfg = load_config()
        except ValueError:
            return 1
        if not cfg["url"] or not cfg["token"]:
            return 1
        # Never print raw token to stdout.
        for k in ("url", "web_base", "public_url"):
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
        except TimeoutError:
            return _fail("timed out")
        except Exception:
            return _fail("unreachable")
        which, base = current_endpoint()
        # Three lines: which endpoint answered, its base, then the raw response
        # for flatten.py. None of the first two can contain a newline.
        print(which)
        print(base)
        print(json.dumps(sessions if sessions is not None else [], allow_nan=False))
        return 0

    if mode == "artwork":
        try:
            cfg = load_config()
        except ValueError as e:
            print(json.dumps({"ok": False, "error": str(e), "posters": {}, "failed": []}, separators=(",", ":"), allow_nan=False))
            return 1
        if not cfg["url"] or not cfg["token"]:
            print(json.dumps({"ok": False, "error": "bad config", "posters": {}, "failed": []}, separators=(",", ":"), allow_nan=False))
            return 1
        raw_arg = argv[1] if len(argv) > 1 else "[]"
        try:
            payload = json.loads(raw_arg)
        except Exception:
            print(json.dumps({"ok": False, "error": "bad targets", "posters": {}, "failed": []}, separators=(",", ":"), allow_nan=False))
            return 1
        if isinstance(payload, dict):
            endpoint = payload.get("endpoint")
            targets = payload.get("targets")
        elif isinstance(payload, list):
            endpoint = argv[2] if len(argv) > 2 else None
            targets = payload
        else:
            print(json.dumps({"ok": False, "error": "bad targets", "posters": {}, "failed": []}, separators=(",", ":"), allow_nan=False))
            return 1
        res = fetch_posters_batch(cfg, endpoint, targets)
        print(json.dumps(res, separators=(",", ":"), allow_nan=False))
        return 0

    return _fail("usage: jellyfin.py config|sessions|artwork")


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))
