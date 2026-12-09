import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons

Item {
  id: root
  visible: false

  property var shell: null
  property var settings: ({})

  readonly property string pluginDir:
    decodeURIComponent(String(Qt.resolvedUrl(".")).replace(/^(?:file|qs):\/\//, "").replace(/\/+$/, ""))

  Commons.Translations { id: i18n; directory: root.pluginDir + "/i18n" }

  readonly property string helperPath: root.pluginDir + "/scripts/ps5_mount.py"

  // Core reactive state
  property bool configured: false
  property string activeProfileId: ""
  property var profiles: []
  property bool mounted: false
  property string mountedProfileId: ""
  property string mountedPath: ""
  property bool remoteReachable: true
  property int vfsPendingWrites: 0
  property var mountedShortcuts: []
  property var discoveredDevices: []
  property bool dependenciesOk: true
  property var missingDeps: []

  // Ephemeral UI / operation state
  property string busyAction: ""
  readonly property bool busy: busyAction !== ""
  property string lastError: ""
  property string lastErrorCode: ""
  property bool recentError: false
  property string statusMessage: ""
  property string probeMessage: ""
  property bool probeReachable: false
  property int _panelOpenCount: 0
  property bool _manualUnmountHold: false
  property int _autoMountBackoffSec: 15

  // Optimistic toggle tracking (-1 = follow reality, 0 = unmounting, 1 = mounting)
  property int _desiredMount: -1
  readonly property bool effectiveMounted: _desiredMount === -1 ? mounted : (_desiredMount === 1)

  readonly property var activeProfile: {
    for (var i = 0; i < profiles.length; i++) {
      if (String(profiles[i].id || "") === activeProfileId) return profiles[i]
    }
    return profiles.length > 0 ? profiles[0] : null
  }

  readonly property int pollIntervalSec: {
    var raw = settings ? settings.pollIntervalSec : undefined
    var n = parseInt(String(raw === undefined || raw === null ? 15 : raw), 10)
    if (!isFinite(n)) n = 15
    return Math.max(5, Math.min(300, n))
  }

  // Serialized command queue
  property var _queue: []
  property var _activeReq: null
  property int _requestGen: 0
  property string _stdoutBuf: ""
  property string _stderrBuf: ""
  property bool _abortedForOverflow: false
  readonly property int _maxStdoutChars: 32768
  readonly property int _maxStderrChars: 4096

  signal stateUpdated()
  signal profileSaved(string savedId)

  function plain(value, maxLen) {
    var s = String(value === undefined || value === null ? "" : value)
    s = s.replace(/[\u0000-\u001F\u007F-\u009F\u202A-\u202E\u2066-\u2069]/g, "")
    s = s.replace(/[<>&]/g, "")
    s = s.replace(/\s+/g, " ").trim()
    var limit = maxLen || 160
    return s.length > limit ? s.substring(0, limit - 1) + "…" : s
  }

  function safeEnvironment() {
    var env = {
      "PATH": "/usr/bin:/bin:/usr/share/omarchy/bin",
      "LC_ALL": "C"
    }
    var keys = [
      "HOME",
      "XDG_RUNTIME_DIR",
      "XDG_STATE_HOME",
      "XDG_CONFIG_HOME",
      "XDG_DATA_HOME",
      "XDG_CACHE_HOME",
      "WAYLAND_DISPLAY",
      "DBUS_SESSION_BUS_ADDRESS",
      "XDG_CURRENT_DESKTOP"
    ]
    for (var i = 0; i < keys.length; i++) {
      var val = Quickshell.env(keys[i])
      if (val !== undefined && val !== null && String(val) !== "") env[keys[i]] = String(val)
    }
    return env
  }

  function panelOpened() {
    _panelOpenCount++
    refresh()
  }

  function panelClosed() {
    _panelOpenCount = Math.max(0, _panelOpenCount - 1)
  }

  function clearError() {
    lastError = ""
    lastErrorCode = ""
    recentError = false
    errorDecayTimer.stop()
  }

  function setError(code, msg) {
    lastErrorCode = String(code || "error")
    lastError = plain(msg, 200)
    recentError = lastError !== ""
    if (recentError) errorDecayTimer.restart()
  }

  function setStatus(msg) {
    statusMessage = plain(msg, 160)
    if (statusMessage !== "") statusClearTimer.restart()
  }

  function notifyUser(title, body) {
    var p = activeProfile
    if (p && p.notify === false) return
    enqueue("notify", { title: plain(title, 80), body: plain(body, 200) }, "notify", null)
  }

  function enqueue(subcommand, payload, actionTag, callback, silent) {
    if (_queue.length >= 4) {
      // Drop oldest queued background poll if full
      if (_queue[0].subcommand === "status") _queue.shift()
      else return false
    }
    _queue.push({
      subcommand: String(subcommand),
      payload: payload === undefined ? null : payload,
      actionTag: String(actionTag || ""),
      callback: callback || null,
      silent: silent === true,
      gen: ++_requestGen
    })
    pumpQueue()
    return true
  }

  function pumpQueue() {
    if (helperProc.running || _activeReq !== null || _queue.length === 0) return
    var req = _queue.shift()
    _activeReq = req
    _stdoutBuf = ""
    _stderrBuf = ""
    _abortedForOverflow = false
    if (req.actionTag !== "" && req.actionTag !== "notify") {
      busyAction = req.actionTag
    }

    helperProc.environment = safeEnvironment()
    helperProc.command = ["/usr/bin/python3", "-I", "-S", root.helperPath, req.subcommand]
    if (req.payload !== null) {
      helperProc.pendingStdin = JSON.stringify(req.payload)
      helperProc.stdinEnabled = true
    } else {
      helperProc.pendingStdin = ""
      helperProc.stdinEnabled = false
    }
    deadlineTimer.restart()
    helperProc.running = true
  }

  function applyStatusPayload(res) {
    if (!res || typeof res !== "object") return
    configured = res.configured === true
    activeProfileId = String(res.activeProfileId || "")
    profiles = Array.isArray(res.profiles) ? res.profiles : []
    mounted = res.mounted === true
    mountedProfileId = String(res.mountedProfileId || "")
    mountedPath = plain(res.mountedPath || "", 200)
    remoteReachable = res.remoteReachable !== false
    var pending = parseInt(String(res.vfsPendingWrites || 0), 10)
    vfsPendingWrites = isFinite(pending) && pending > 0 ? pending : 0
    mountedShortcuts = Array.isArray(res.mountedShortcuts) ? res.mountedShortcuts.slice(0, 8) : []
    var missing = Array.isArray(res.missingDeps) ? res.missingDeps : []
    missingDeps = missing
    dependenciesOk = missing.length === 0
    if (_desiredMount !== -1 && mounted === (_desiredMount === 1)) {
      _desiredMount = -1
    }
    stateUpdated()
  }

  function handleResponse(req, exitCode) {
    var rawOut = _stdoutBuf.trim()
    var rawErr = _stderrBuf.trim()
    _stdoutBuf = ""
    _stderrBuf = ""

    if (_abortedForOverflow) {
      _desiredMount = -1
      setError("overflow", i18n.t("error.generic").arg("Response exceeded limit"))
      return
    }

    var parsed = null
    if (rawOut !== "") {
      try {
        parsed = JSON.parse(rawOut)
      } catch (e) {
        parsed = null
      }
    }

    if (!parsed || typeof parsed !== "object") {
      _desiredMount = -1
      if (req.subcommand !== "notify") {
        var detail = plain(rawErr || ("exit " + exitCode), 140)
        setError("parse_error", i18n.t("error.generic").arg(detail))
      }
      return
    }

    if (req.subcommand === "status") {
      if (parsed.ok) applyStatusPayload(parsed)
      return
    }

    if (req.subcommand === "probe") {
      if (!req.silent) {
        if (parsed.ok && parsed.reachable) {
          probeReachable = true
          probeMessage = i18n.t("status.probeSuccess")
            .arg(plain(parsed.host, 80))
            .arg(String(parsed.port || ""))
            .arg(Commons.I18n.formatNumber(Number(parsed.latencyMs || 1), 0))
          setStatus(probeMessage)
        } else {
          probeReachable = false
          probeMessage = i18n.t("status.probeFailed")
            .arg(plain(parsed.host || "", 80))
            .arg(String(parsed.port || ""))
          setError("probe_failed", probeMessage)
        }
      }
      if (req.callback) req.callback(parsed)
      return
    }

    if (req.subcommand === "discover") {
      if (parsed.ok && Array.isArray(parsed.devices)) {
        discoveredDevices = parsed.devices.slice(0, 8)
      } else {
        discoveredDevices = []
        if (parsed.error) setError(parsed.code || "discover_failed", parsed.error)
      }
      if (req.callback) req.callback(parsed)
      return
    }

    if (req.subcommand === "copy-path") {
      if (parsed.ok) {
        setStatus(i18n.t("status.copiedPath").arg(plain(parsed.copied || "", 120)))
      } else {
        setError(parsed.code, parsed.error)
      }
      return
    }

    if (req.subcommand === "open-folder" || req.subcommand === "open-terminal" || req.subcommand === "notify") {
      if (!parsed.ok && req.subcommand !== "notify") setError(parsed.code, parsed.error)
      return
    }

    if (parsed.ok) {
      clearError()
      applyStatusPayload(parsed)
      if (req.subcommand === "mount" && parsed.mountedNow) {
        _manualUnmountHold = false
        _autoMountBackoffSec = pollIntervalSec
        var mp = plain(parsed.mountedPath || "", 120)
        setStatus(i18n.t("status.mountedToast").arg(mp))
        notifyUser(i18n.t("hero.defaultTitle"), i18n.t("status.mountedToast").arg(mp))
      } else if (req.subcommand === "unmount" && parsed.unmountedNow) {
        var p = activeProfile
        var up = plain(p ? p.mountPath : "", 120)
        setStatus(i18n.t("status.unmountedToast").arg(up))
        notifyUser(i18n.t("hero.defaultTitle"), i18n.t("status.unmountedToast").arg(up))
      } else if (req.subcommand === "profile-save") {
        profileSaved(String(parsed.savedProfileId || ""))
      }
    } else {
      _desiredMount = -1
      var code = String(parsed.code || "error")
      var prof = activeProfile
      if (code === "unreachable" && prof) {
        setError(code, i18n.t("error.unreachable").arg(plain(prof.host, 80)).arg(String(prof.port)))
      } else if (code === "non_empty_dir" && prof) {
        setError(code, i18n.t("error.nonEmptyDir").arg(plain(prof.mountPath, 120)))
      } else if (code === "busy" && prof) {
        setError(code, i18n.t("status.busyUnmountHint").arg(plain(prof.mountPath, 120)))
      } else if (code === "vfs_pending") {
        setError(code, i18n.t("status.vfsPendingHint").arg(Commons.I18n.formatNumber(Number(parsed.pendingWrites || 1), 0)))
      } else if (code === "mounted_other") {
        setError(code, i18n.t("error.mountedOther").arg(plain(mountedPath || (prof ? prof.name : ""), 80)))
      } else {
        setError(code, parsed.error || i18n.t("error.generic").arg(code))
      }
    }

    if (req.callback) req.callback(parsed)
  }

  function refresh() {
    enqueue("status", null, "", null)
  }

  function mountActive() {
    if (busy || !activeProfile) return
    clearError()
    statusMessage = ""
    _manualUnmountHold = false
    _desiredMount = 1
    enqueue("mount", { id: activeProfile.id }, "mount", null)
  }

  function unmountActive(force) {
    if (busy) return
    var targetId = mountedProfileId !== "" ? mountedProfileId : activeProfileId
    if (targetId === "") return
    clearError()
    statusMessage = ""
    _manualUnmountHold = true
    _desiredMount = 0
    enqueue("unmount", { id: targetId, force: force === true }, "unmount", null)
  }

  function toggleMount() {
    if (busy) return
    if (mounted) unmountActive(false)
    else mountActive()
  }

  function probeActive() {
    if (busy || !activeProfile) return
    clearError()
    probeMessage = i18n.t("status.probeChecking")
      .arg(plain(activeProfile.host, 80))
      .arg(String(activeProfile.port))
    setStatus(probeMessage)
    enqueue("probe", { id: activeProfile.id }, "probe", null)
  }

  function saveProfile(data, callback) {
    clearError()
    enqueue("profile-save", data, "save", callback || null)
  }

  function deleteProfile(id, callback) {
    clearError()
    enqueue("profile-delete", { id: String(id || "") }, "save", callback || null)
  }

  function selectProfile(id) {
    clearError()
    enqueue("profile-select", { id: String(id || "") }, "select", null)
  }

  function openMountedFolder(subpath) {
    var targetId = mountedProfileId !== "" ? mountedProfileId : activeProfileId
    if (targetId === "") return
    var payload = { id: targetId }
    if (subpath && String(subpath) !== "") payload.subpath = String(subpath)
    enqueue("open-folder", payload, "", null)
  }

  function openMountedTerminal(subpath) {
    var targetId = mountedProfileId !== "" ? mountedProfileId : activeProfileId
    if (targetId === "") return
    var payload = { id: targetId }
    if (subpath && String(subpath) !== "") payload.subpath = String(subpath)
    enqueue("open-terminal", payload, "", null)
  }

  function discoverLan(callback) {
    if (busy) return
    clearError()
    discoveredDevices = []
    enqueue("discover", null, "discover", callback || null)
  }

  function copyActivePath() {
    var targetId = mountedProfileId !== "" ? mountedProfileId : activeProfileId
    if (targetId === "") return
    enqueue("copy-path", { id: targetId }, "", null)
  }

  Process {
    id: helperProc
    property string pendingStdin: ""
    clearEnvironment: true

    onStarted: {
      if (stdinEnabled) {
        write(pendingStdin)
        pendingStdin = ""
        stdinEnabled = false
      }
    }

    stdout: SplitParser {
      splitMarker: ""
      onRead: function(chunk) {
        if (root._abortedForOverflow) return
        root._stdoutBuf += chunk
        if (root._stdoutBuf.length > root._maxStdoutChars) {
          root._abortedForOverflow = true
          helperProc.signal(15)
          killTimer.restart()
        }
      }
    }

    stderr: SplitParser {
      splitMarker: ""
      onRead: function(chunk) {
        if (root._stderrBuf.length < root._maxStderrChars) {
          root._stderrBuf += chunk.slice(0, root._maxStderrChars - root._stderrBuf.length)
        }
      }
    }

    onExited: function(exitCode) {
      deadlineTimer.stop()
      killTimer.stop()
      var req = root._activeReq
      root._activeReq = null
      root.busyAction = ""
      if (req) root.handleResponse(req, exitCode)
      Qt.callLater(root.pumpQueue)
    }
  }

  Timer {
    id: deadlineTimer
    interval: 20000
    repeat: false
    onTriggered: {
      if (helperProc.running) {
        root._abortedForOverflow = true
        helperProc.signal(15)
        killTimer.restart()
      }
    }
  }

  Timer {
    id: killTimer
    interval: 2000
    repeat: false
    onTriggered: {
      if (helperProc.running) helperProc.signal(9)
    }
  }

  Timer {
    id: pollTimer
    interval: root.pollIntervalSec * 1000
    repeat: true
    running: (root.mounted || root._panelOpenCount > 0) && !root.busy
    onTriggered: root.refresh()
  }

  Timer {
    id: autoMountTimer
    interval: Math.max(15000, root._autoMountBackoffSec * 1000)
    repeat: true
    running: !root.mounted && !root.busy && root.configured && root.activeProfile !== null && root.activeProfile.autoMount === true
    onTriggered: {
      if (!root.activeProfile || root.mounted || root.busy) return
      root.enqueue("probe", { id: root.activeProfile.id }, "", function(res) {
        if (res && res.ok && res.reachable) {
          root._autoMountBackoffSec = root.pollIntervalSec
          if (!root._manualUnmountHold && !root.mounted && !root.busy) {
            root.mountActive()
          }
        } else {
          root._manualUnmountHold = false
          root._autoMountBackoffSec = Math.min(60, Math.max(root.pollIntervalSec, root._autoMountBackoffSec * 2))
        }
      }, true)
    }
  }

  Timer {
    id: errorDecayTimer
    interval: 45000
    repeat: false
    onTriggered: root.recentError = false
  }

  Timer {
    id: statusClearTimer
    interval: 5000
    repeat: false
    onTriggered: root.statusMessage = ""
  }

  Component.onCompleted: refresh()

  Component.onDestruction: {
    pollTimer.stop()
    autoMountTimer.stop()
    deadlineTimer.stop()
    killTimer.stop()
    if (helperProc.running) helperProc.signal(15)
  }
}
