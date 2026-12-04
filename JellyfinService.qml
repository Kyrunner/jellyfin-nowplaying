// Owns the poll, async artwork fetch, and parsed state. Knows nothing about how it is drawn.
import QtQuick
import Quickshell.Io

Item {
  id: svc

  property int refreshIntervalSec: 10
  readonly property string pluginDir: Qt.resolvedUrl(".").toString().replace("file://", "")

  readonly property int maxStreams: 25
  readonly property int maxReasons: 12
  readonly property int maxDurationSec: 31536000
  readonly property int artworkCooldownMs: 60000

  // ---- state the panel reads ----
  property bool ok: false
  property string error: "starting"
  property var streams: []
  property bool stale: false          // last poll failed but we still have old data
  property string endpoint: ""        // "lan" or "public": which address answered

  // True only once a failure has persisted past the grace window, or when the
  // problem is a configuration one, which is never transient. Panels render
  // errors from this, not from !ok, so a cold boot stays quiet.
  readonly property bool faulted: readiness.faulted
                                  || svc.error === "not configured"
                                  || svc.error === "bad config"

  // Seconds since the last AUTHORITATIVE poll. The panel adds this to a stream's
  // position_sec so the readout advances every second instead of jumping by
  // refreshIntervalSec (10 s by default) — the poll stays the source of truth and
  // resets this to 0, so drift can never accumulate past one interval.
  property int tick: 0
  readonly property int count: streams ? streams.length : 0
  readonly property bool anyTranscoding: {
    for (let i = 0; i < count; i++) if (streams[i].transcoding) return true
    return false
  }
  readonly property string barSummary: {
    if (!ok) return error
    if (count === 0) return "nothing playing"
    return count === 1 ? streams[0].title : count + " streams"
  }

  // Per-worker completion guards so stdout completion, onExited, and watchdogs
  // never double-handle a single process invocation.
  property bool pollHandled: true
  property bool actionHandled: true
  property bool artworkHandled: true
  property var artworkFailedUntil: ({})
  property var artworkInFlight: []

  function cleanText(val, maxLen, fallback) {
    if (typeof val !== "string") return fallback
    var s = val.replace(/[\x00-\x1f\x7f]+/g, " ").trim()
    if (s === "") return fallback
    if (s.length > maxLen) s = s.slice(0, maxLen).trim()
    return s === "" ? fallback : s
  }

  function safeId(val) {
    if (typeof val !== "string") return ""
    return /^[A-Za-z0-9_-]{1,128}$/.test(val) ? val : ""
  }

  function safePosterUri(u) {
    if (typeof u !== "string") return ""
    if (!/^file:\/\/\/[^\x00-\x1f?#]+\/[0-9a-f]{32}\.(png|jpg|webp|gif)$/.test(u)) return ""
    if (/(?:^|\/)\.\.(?:\/|$)|%2e|%2f|%5c/i.test(u)) return ""
    return u
  }

  function safeWebUrl(u) {
    if (typeof u !== "string") return ""
    if (!/^https?:\/\/[^\s\x00-\x1f]+$/i.test(u)) return ""
    return u
  }

  function safeNonNegInt(val, cap) {
    var n = Number(val)
    if (!isFinite(n) || n < 0) return 0
    return Math.min(Math.floor(n), cap)
  }

  function safeBitrate(val) {
    if (val === null || val === undefined) return null
    var n = Number(val)
    if (!isFinite(n) || n < 0 || n > 10000) return null
    return Math.round(n * 10) / 10
  }

  function sanitizeStreams(rawList) {
    if (!Array.isArray(rawList)) return []
    var out = []
    var limit = Math.min(rawList.length, svc.maxStreams)
    for (var i = 0; i < limit; i++) {
      var s = rawList[i]
      if (!s || typeof s !== "object") continue
      var reasons = []
      if (Array.isArray(s.reasons)) {
        var rlim = Math.min(s.reasons.length, svc.maxReasons)
        for (var j = 0; j < rlim; j++) {
          var r = cleanText(s.reasons[j], 64, "")
          if (r !== "") reasons.push(r)
        }
      }
      var sid = safeId(s.session_id)
      var controllable = !!s.controllable && sid !== ""
      var pt = null
      if (s.poster_target && typeof s.poster_target === "object") {
        var pid = safeId(s.poster_target.item_id)
        var ptag = safeId(s.poster_target.tag)
        if (pid !== "" && ptag !== "") pt = { item_id: pid, tag: ptag }
      }
      out.push({
        title: cleanText(s.title, 256, "Unknown"),
        user: cleanText(s.user, 128, "?"),
        device: cleanText(s.device, 128, "?"),
        client: cleanText(s.client, 128, "?"),
        paused: !!s.paused,
        position_sec: safeNonNegInt(s.position_sec, svc.maxDurationSec),
        duration_sec: safeNonNegInt(s.duration_sec, svc.maxDurationSec),
        transcoding: !!s.transcoding,
        bitrate_mbps: safeBitrate(s.bitrate_mbps),
        video_codec: cleanText(s.video_codec, 64, ""),
        audio_codec: cleanText(s.audio_codec, 64, ""),
        reasons: reasons,
        hw_accel: cleanText(s.hw_accel, 64, ""),
        video_label: cleanText(s.video_label, 256, ""),
        video_range: cleanText(s.video_range, 64, ""),
        item_id: safeId(s.item_id),
        poster_url: safePosterUri(s.poster_url),
        poster_target: pt,
        session_id: sid,
        controllable: controllable,
        can_seek: !!s.can_seek && controllable,
        control_error: cleanText(s.control_error, 160, ""),
        web_url: safeWebUrl(s.web_url)
      })
    }
    return out
  }

  function markArtworkCooldown(keys) {
    if (!Array.isArray(keys) || keys.length === 0) return
    var now = Date.now()
    var map = Object.assign({}, svc.artworkFailedUntil)
    for (var i = 0; i < keys.length; i++) {
      var k = String(keys[i] || "")
      if (k !== "") map[k] = now + svc.artworkCooldownMs
    }
    // Prune expired and cap negative-cache size.
    var active = Object.keys(map).filter(function(k) { return map[k] > now })
    if (active.length > 64) {
      active.sort(function(a, b) { return map[b] - map[a] })
      active = active.slice(0, 64)
    }
    var next = {}
    for (var j = 0; j < active.length; j++) next[active[j]] = map[active[j]]
    svc.artworkFailedUntil = next
  }

  function scheduleArtwork(list, ep) {
    if (artwork.running || !Array.isArray(list) || list.length === 0) return
    var now = Date.now()
    var seen = {}
    var targets = []
    for (var i = 0; i < list.length && targets.length < 8; i++) {
      var s = list[i]
      if (!s || s.poster_url !== "" || !s.poster_target) continue
      var itemId = safeId(s.poster_target.item_id)
      var tag = safeId(s.poster_target.tag)
      if (itemId === "" || tag === "") continue
      var k = itemId + ":" + tag
      if (seen[k]) continue
      if (svc.artworkFailedUntil[k] && svc.artworkFailedUntil[k] > now) continue
      seen[k] = true
      targets.push({ item_id: itemId, tag: tag })
    }
    if (targets.length === 0) return
    svc.artworkHandled = false
    svc.artworkInFlight = targets.map(function(t) { return t.item_id + ":" + t.tag })
    var payload = JSON.stringify({ endpoint: ep === "public" ? "public" : "lan", targets: targets })
    artwork.command = ["bash", svc.pluginDir + "/backend.sh", "artwork", payload]
    artworkExitRecover.stop()
    artworkWatchdog.restart()
    artwork.running = true
  }

  function applyArtworkResult(postersMap) {
    if (!postersMap || typeof postersMap !== "object" || !Array.isArray(svc.streams)) return
    var changed = false
    var next = []
    for (var i = 0; i < svc.streams.length; i++) {
      var s = svc.streams[i]
      if (s && s.poster_url === "" && s.poster_target) {
        var k = s.poster_target.item_id + ":" + s.poster_target.tag
        var uri = safePosterUri(postersMap[k])
        if (uri !== "") {
          var copy = Object.assign({}, s, { poster_url: uri, poster_target: null })
          next.push(copy)
          changed = true
          continue
        }
      }
      next.push(s)
    }
    if (changed) svc.streams = next
  }

  // ---- poll worker + watchdog ----
  Timer {
    id: pollWatchdog
    interval: 22000
    repeat: false
    onTriggered: {
      pollExitRecover.stop()
      if (poll.running) poll.running = false
      if (!svc.pollHandled) {
        svc.pollHandled = true
        svc.stale = svc.count > 0
        svc.ok = false
        svc.error = "timed out"
        readiness.failed()
      }
    }
  }

  Timer {
    id: pollExitRecover
    interval: 100
    repeat: false
    onTriggered: {
      if (!svc.pollHandled && !poll.running) {
        svc.pollHandled = true
        pollWatchdog.stop()
        svc.stale = svc.count > 0
        svc.ok = false
        svc.error = "failed"
        readiness.failed()
      }
    }
  }

  Process {
    id: poll
    command: ["bash", svc.pluginDir + "/backend.sh"]
    running: false
    onExited: function() {
      if (!svc.pollHandled) pollExitRecover.restart()
    }
    onRunningChanged: {
      if (!running) {
        pollWatchdog.stop()
        if (!svc.pollHandled) pollExitRecover.restart()
      }
    }
    stdout: StdioCollector {
      onStreamFinished: {
        if (svc.pollHandled) return
        svc.pollHandled = true
        pollWatchdog.stop()
        pollExitRecover.stop()
        var raw = this.text ? this.text.trim() : ""
        if (raw === "") {
          svc.stale = svc.count > 0
          svc.ok = false
          svc.error = "no output"
          readiness.failed()
          return
        }
        try {
          let d = JSON.parse(raw)
          svc.ok = !!d.ok
          svc.error = d.error ? svc.cleanText(String(d.error), 160, "") : ""
          if (d.ok) {
            var ep = (d.endpoint === "public") ? "public" : "lan"
            var nextStreams = svc.sanitizeStreams(d.streams || [])
            svc.streams = nextStreams
            svc.stale = false
            svc.tick = 0
            svc.endpoint = ep
            readiness.succeeded()
            svc.scheduleArtwork(nextStreams, ep)
          } else {
            svc.stale = svc.count > 0   // keep last-known, mark it stale
            readiness.failed()
          }
        } catch (e) {
          svc.ok = false
          svc.error = "unparseable"
          svc.stale = svc.count > 0
          readiness.failed()
        }
      }
    }
  }

  // ---- async artwork worker + watchdog ----
  Timer {
    id: artworkWatchdog
    interval: 12000
    repeat: false
    onTriggered: {
      artworkExitRecover.stop()
      if (artwork.running) artwork.running = false
      if (!svc.artworkHandled) {
        svc.artworkHandled = true
        svc.markArtworkCooldown(svc.artworkInFlight)
        svc.artworkInFlight = []
      }
    }
  }

  Timer {
    id: artworkExitRecover
    interval: 100
    repeat: false
    onTriggered: {
      if (!svc.artworkHandled && !artwork.running) {
        svc.artworkHandled = true
        artworkWatchdog.stop()
        svc.markArtworkCooldown(svc.artworkInFlight)
        svc.artworkInFlight = []
      }
    }
  }

  Process {
    id: artwork
    running: false
    onExited: function() {
      if (!svc.artworkHandled) artworkExitRecover.restart()
    }
    onRunningChanged: {
      if (!running) {
        artworkWatchdog.stop()
        if (!svc.artworkHandled) artworkExitRecover.restart()
      }
    }
    stdout: StdioCollector {
      onStreamFinished: {
        if (svc.artworkHandled) return
        svc.artworkHandled = true
        artworkWatchdog.stop()
        artworkExitRecover.stop()
        var inFlight = svc.artworkInFlight
        svc.artworkInFlight = []
        var raw = this.text ? this.text.trim() : ""
        if (raw === "") {
          svc.markArtworkCooldown(inFlight)
          return
        }
        try {
          let d = JSON.parse(raw)
          if (d && d.ok) {
            if (Array.isArray(d.failed) && d.failed.length > 0) {
              svc.markArtworkCooldown(d.failed)
            }
            if (d.posters && typeof d.posters === "object") {
              svc.applyArtworkResult(d.posters)
            }
          } else {
            svc.markArtworkCooldown(inFlight)
          }
        } catch (e) {
          svc.markArtworkCooldown(inFlight)
        }
      }
    }
  }

  // Set while a command is in flight so every button disables at once, rather than
  // letting a second click race the first.
  property string busyKey: ""
  property string actionError: ""

  Timer {
    id: actionWatchdog
    interval: 25000
    repeat: false
    onTriggered: {
      actionExitRecover.stop()
      if (action.running) action.running = false
      if (!svc.actionHandled) {
        svc.actionHandled = true
        svc.actionError = "timed out"
        svc.busyKey = ""
        settle.restart()
      }
    }
  }

  Timer {
    id: actionExitRecover
    interval: 100
    repeat: false
    onTriggered: {
      if (!svc.actionHandled && !action.running) {
        svc.actionHandled = true
        actionWatchdog.stop()
        svc.actionError = "failed"
        svc.busyKey = ""
        settle.restart()
      }
    }
  }

  Process {
    id: action
    running: false
    onExited: function() {
      if (!svc.actionHandled) actionExitRecover.restart()
    }
    onRunningChanged: {
      if (!running) {
        actionWatchdog.stop()
        if (!svc.actionHandled) actionExitRecover.restart()
      }
    }
    stdout: StdioCollector {
      onStreamFinished: {
        if (svc.actionHandled) return
        svc.actionHandled = true
        actionWatchdog.stop()
        actionExitRecover.stop()
        var raw = this.text ? this.text.trim() : ""
        var good = false, msg = "failed"
        try {
          let d = JSON.parse(raw)
          good = !!d.ok
          msg = d.error ? svc.cleanText(String(d.error), 160, "failed") : "failed"
        } catch (e) {}
        svc.actionError = good ? "" : String(msg)
        svc.busyKey = ""
        settle.restart()
      }
    }
  }

  // Deferred, not immediate: the client ACKs through Jellyfin before it has applied
  // the command, so polling straight away reads the PRE-command state and the panel
  // flips a beat later. Same lag the Kodi widget accounts for.
  Timer {
    id: settle
    interval: 400
    repeat: false
    onTriggered: svc.refresh()
  }

  function refresh() {
    if (poll.running) return
    svc.pollHandled = false
    pollExitRecover.stop()
    pollWatchdog.restart()
    poll.running = true
  }

  function control(sessionId, act) {
    var sid = safeId(sessionId)
    if (action.running || busyKey !== "" || sid === "") return
    svc.actionHandled = false
    busyKey = sid + "/" + String(act)
    actionError = ""
    action.command = ["bash", pluginDir + "/backend.sh", "control", sid, String(act)]
    actionExitRecover.stop()
    actionWatchdog.restart()
    action.running = true
  }

  // Owns the poll cadence. While a poll is failing it retries faster than the
  // configured interval and stays silent, so the ~10s between the bar appearing
  // and WiFi associating does not render as a fault. See Readiness.qml.
  Readiness {
    id: readiness
    refreshIntervalSec: Math.max(5, svc.refreshIntervalSec)
    onPoll: svc.refresh()
  }

  // 1 Hz clock for the live position. Deliberately gated on `count > 0` so an idle
  // server costs zero per-second wakeups on a laptop — it only runs while something
  // is actually playing.
  Timer {
    interval: 1000
    running: svc.count > 0
    repeat: true
    onTriggered: svc.tick += 1
  }
}
