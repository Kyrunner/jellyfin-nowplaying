#!/usr/bin/env bash
# Jellyfin "now playing" -> one compact JSON line on stdout.
#
# The ONLY entry point in this plugin that talks to Jellyfin. Kept as a script,
# not QML, so it can be run and tested directly from a terminal.
#
#   backend.sh                             poll /Sessions (local poster cache only)
#   backend.sh control <session_id> <act>  send one transport/volume command
#   backend.sh artwork <json_targets>      fetch & sanitize uncached posters async
#
# Config: ~/.config/omarchy-jellyfin/config.json (mode 600)
#   {"url":"https://jellyfin.example.com","token":"...",
#    "web_base":"https://jellyfin.example.com",
#    "public_url":"https://jellyfin.example.com"}
set -uo pipefail

CFG="${OMARCHY_JELLYFIN_CONFIG:-$HOME/.config/omarchy-jellyfin/config.json}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export OMARCHY_JELLYFIN_CONFIG="$CFG"

HAS_TIMEOUT=0
command -v timeout >/dev/null 2>&1 && HAS_TIMEOUT=1

run_timed() {
  local secs="$1"
  shift
  if [ "$HAS_TIMEOUT" -eq 1 ]; then
    timeout -k 2 "$secs" "$@"
  else
    "$@"
  fi
}

fail() { printf '{"ok":false,"error":"%s","streams":[]}\n' "$1"; exit 1; }

[ -e "$CFG" ] || fail "not configured"
[ -f "$CFG" ] && [ -r "$CFG" ] || fail "bad config"

MODE="${1:-poll}"

# Transport is a separate entry point. The token reaches the helper through the
# config file PATH, never argv, so it stays out of `ps`.
if [ "$MODE" = "control" ]; then
  [ $# -eq 3 ] || { printf '{"ok":false,"error":"usage: control <session_id> <action>"}\n'; exit 1; }
  OUT=$(run_timed 20 python3 "$DIR/control.py" "$2" "$3")
  RC=$?
  if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
    printf '{"ok":false,"error":"timed out"}\n'
    exit 1
  fi
  if [ -n "$OUT" ]; then
    printf '%s\n' "$OUT"
  elif [ "$RC" -ne 0 ]; then
    printf '{"ok":false,"error":"failed"}\n'
  fi
  exit "$RC"
fi

# Dedicated asynchronous artwork worker invoked by QML after poll publishes.
if [ "$MODE" = "artwork" ]; then
  [ $# -ge 2 ] && [ $# -le 3 ] || { printf '{"ok":false,"error":"usage: artwork <targets_json> [endpoint]","posters":{},"failed":[]}\n'; exit 1; }
  if [ $# -eq 3 ]; then
    OUT=$(run_timed 8 python3 "$DIR/jellyfin.py" artwork "$2" "$3")
  else
    OUT=$(run_timed 8 python3 "$DIR/jellyfin.py" artwork "$2")
  fi
  RC=$?
  if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
    printf '{"ok":false,"error":"timed out","posters":{},"failed":[]}\n'
    exit 1
  fi
  if [ -n "$OUT" ]; then
    printf '%s\n' "$OUT"
  elif [ "$RC" -ne 0 ]; then
    printf '{"ok":false,"error":"failed","posters":{},"failed":[]}\n'
  fi
  exit "$RC"
fi

# Validate config and read non-secret fields (url, web_base, public_url).
# The raw API token is validated inside jellyfin.py and never printed to stdout.
FIELDS=$(run_timed 5 python3 "$DIR/jellyfin.py" config)
RC=$?
if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
  fail "timed out"
elif [ "$RC" -ne 0 ]; then
  fail "bad config"
fi

{ IFS= read -r URL; IFS= read -r WEB_BASE; IFS= read -r PUBLIC_URL; } <<<"$FIELDS"
[ -n "${URL:-}" ] || fail "bad config"

# Three lines back: which endpoint answered, its base, then the /Sessions body.
# On failure jellyfin.py prints the {"ok":false,...} line itself and exits 1.
OUT=$(run_timed 16 python3 "$DIR/jellyfin.py" sessions)
RC=$?
if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
  fail "timed out"
elif [ "$RC" -ne 0 ]; then
  if [ -n "$OUT" ]; then
    printf '%s\n' "$OUT"
    exit 1
  fi
  fail "unreachable"
fi

{ IFS= read -r ENDPOINT; IFS= read -r API_BASE; } <<<"$OUT"
JSON=$(printf '%s\n' "$OUT" | sed '1,2d')

# flatten.py reads only the local validated poster cache (zero network I/O) and
# emits poster_target for uncached posters so playback publishes immediately.
FLAT=$(printf '%s' "$JSON" | run_timed 5 python3 "$DIR/flatten.py" "$WEB_BASE" "$API_BASE" "$ENDPOINT")
RC=$?
if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
  fail "timed out"
elif [ "$RC" -ne 0 ] || [ -z "$FLAT" ]; then
  fail "bad response"
fi
printf '%s\n' "$FLAT"
