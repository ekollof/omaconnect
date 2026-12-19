import QtQuick
import Quickshell
import Quickshell.Io
import "Model.js" as Model

// Backend bridge to the kcd daemon (AUR kcd-bin).
// One-shot state goes through short-lived `kcd … --json` processes;
// liveness comes from one long-lived `kcd watch --json` stream parsed
// line-by-line. All parsing lives in Model.js; this object only owns
// processes, timers, and plain-data properties for the panel.
Item {
  id: root

  property var settings: ({})

  // Daemon health: "checking" | "up" | "down" | "missing".
  property string daemonState: "checking"
  property bool kcdInstalled: true
  property string daemonVersion: ""
  property string daemonUptime: ""
  property int deviceCount: 0
  property int connectedCount: 0

  // Plain-data device rows: {id, name, type, state, connected}.
  property var devices: []
  // deviceId -> {charge, charging}.
  property var batteries: ({})
  // Replyable phone notifications, newest first (capped): {deviceId, replyId, appName, title, text, timestamp}.
  property var replyable: []
  // Recent incoming SMS, newest first (capped): {deviceId, sender, body, date, threadId}.
  property var smsList: []
  // Phone now-playing state: {player, title, artist, album, isPlaying} or null.
  property var nowPlaying: null
  // Cached phone address book (kcd >= 1.18): {uid, name, phones[], emails[]}.
  // Support is capability-probed, not version-gated: release builds report
  // `version: "dev"` in `status --json`, so a version check alone would
  // never match. contactsUnsupported flips true only on a definitive
  // missing-subcommand answer (or a parseable version below 1.18).
  property var contacts: []
  property bool contactsBusy: false
  property bool contactsEmptyHint: false
  property bool contactsLoaded: false
  property bool contactsProbed: false
  property bool contactsUnsupported: false
  property bool contactsAvailable: false
  // Pending outbound pair requests we initiated (deviceId -> true) so the
  // panel can show "Pair requested…" instead of flipping back to Unpaired.
  property var pendingPairs: ({})

  property bool refreshing: false
  property string actionStatus: ""
  property string lastError: ""
  property string doctorSummary: ""
  property var notifyQueue: []
  readonly property int notifyLimit: 8
  property bool notifyRunning: false

  readonly property bool busy: statusProc.running || devicesProc.running || actionProc.running || doctorProc.running
  readonly property int refreshIntervalSec: {
    var n = parseInt(String(settings && settings.refreshIntervalSec !== undefined ? settings.refreshIntervalSec : 30), 10)
    if (!isFinite(n)) n = 30
    return Math.min(3600, Math.max(5, n))
  }
  readonly property int replyableLimit: 5
  readonly property int smsLimit: 5
  // Byte ceilings enforced by bin/omaconnect-exec (see its header): QML-side
  // collectors/parsers accumulate without bounds, and this data is
  // phone-influenced. One-shot stdout/stderr each capped at runCap; watch
  // records longer than watchLineCap are dropped (see watchDrops).
  readonly property int runCap: 1048576
  readonly property int watchLineCap: 65536

  // Absolute path of the bundled framing helper, resolved against this file
  // so the installed clone location never matters.
  readonly property string helperBin: {
    var url = String(Qt.resolvedUrl("bin/omaconnect-exec"))
    if (url.indexOf("file://") === 0) url = url.slice(7)
    try { url = decodeURIComponent(url) } catch (e) {}
    return url
  }

  // ---------- in-panel file browser (outbound share) ----------
  // Native Qt dialogs are out: instantiating the GTK platform file chooser
  // inside the shell process crashes quickshell (gvfs abort in the crash
  // log). Listing via `ls` and rendering rows in the panel instead.

  property string browseDir: ""
  property var browseEntries: [] // {name, isDir, path}, capped at browseLimit
  property bool browseBusy: false
  property bool browseTruncated: false
  readonly property int browseLimit: 2000

  function browseHome() {
    browse(Quickshell.env("HOME") || "/home")
  }

  function browseUp() {
    var dir = String(browseDir || "")
    if (dir === "" || dir === "/") {
      browse("/")
      return
    }
    var trimmed = dir.charAt(dir.length - 1) === "/" ? dir.slice(0, -1) : dir
    var slash = trimmed.lastIndexOf("/")
    browse(slash <= 0 ? "/" : trimmed.slice(0, slash))
  }

  function joinPath(dir, name) {
    var d = String(dir || "")
    var n = String(name || "")
    if (d === "" || d === "/") return "/" + n
    return d.charAt(d.length - 1) === "/" ? d + n : d + "/" + n
  }

  function browse(path) {
    var dir = String(path || "").trim()
    if (dir === "" || browseProc.running) return
    browseBusy = true
    browseProc.command = [root.helperBin, "run", String(root.runCap), "--",
      "ls", "-1A", "-p", "--group-directories-first", "--", dir]
    browseProc.running = true
  }

  // First connected+paired device, or first connected device — the pill and
  // most actions target this one.
  readonly property var primaryDevice: {
    var list = devices || []
    for (var i = 0; i < list.length; i++)
      if (list[i] && list[i].connected && Model.isPaired(list[i])) return list[i]
    for (var j = 0; j < list.length; j++)
      if (list[j] && list[j].connected) return list[j]
    return null
  }

  readonly property var primaryBattery: {
    if (!primaryDevice) return null
    return batteries[primaryDevice.id] || null
  }

  // kcd 1.18 added `contacts list --json`; older daemons keep the manual
  // number-entry behaviour (no contacts UI, no probing). Optimistic until
  // proven otherwise so "dev"-versioned 1.18+ builds work out of the box.
  readonly property bool contactsSupported: !contactsUnsupported

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function deviceById(id) {
    var list = devices || []
    for (var i = 0; i < list.length; i++)
      if (list[i] && String(list[i].id) === String(id)) return list[i]
    return null
  }

  function deviceName(id) {
    var dev = deviceById(id)
    return dev ? dev.name : String(id || "Unknown device")
  }

  // ---------- polling ----------

  function refresh() {
    if (!statusProc.running) {
      refreshing = true
      statusProc.running = true
    }
  }

  function refreshDevices() {
    if (daemonState !== "up" || devicesProc.running) return
    devicesProc.running = true
  }

  function refreshMpris() {
    if (daemonState !== "up" || mprisProc.running) return
    if (!Model.canPollMpris(devices)) {
      nowPlaying = null
      return
    }
    mprisProc.running = true
  }

  // ---------- actions (all detached one-shots through actionProc) ----------

  property string _pendingAction: ""
  property string _pendingDeviceId: ""
  property string _pendingReplyId: ""
  property string _actionOutput: ""
  property string _actionInput: ""

  function runAction(tag, deviceId, args, privateRequest) {
    if (actionProc.running) {
      lastError = "Another action is still running"
      return
    }
    _pendingAction = tag
    _pendingDeviceId = String(deviceId || "")
    _pendingReplyId = tag === "reply" ? String(privateRequest.payload.replyId) : ""
    _actionOutput = ""
    lastError = ""
    actionStatus = ""
    _actionInput = privateRequest ? JSON.stringify(privateRequest) : ""
    actionProc.command = privateRequest
      ? [root.helperBin, "private"]
      : [root.helperBin, "run", String(root.runCap), "--", "kcd"].concat(args)
    actionProc.running = true
  }

  function pairDevice(id) {
    if (actionProc.running) {
      lastError = "Another action is still running"
      return
    }
    var accepting = Model.pairRequestedByPeer(deviceById(id))
    if (!accepting) pendingPairs = Object.assign({}, pendingPairs, { [String(id)]: true })
    runAction(accepting ? "pair-accept" : "pair", id, ["pair", String(id)])
  }

  function unpairDevice(id) {
    runAction("unpair", id, ["unpair", String(id)])
  }

  function pingDevice(id) {
    runAction("ping", id, ["ping", String(id)])
  }

  function findPhone(id) {
    runAction("findmyphone", id, ["findmyphone", String(id)])
  }

  function muteCall(id) {
    runAction("mute", id, ["call", "mute", String(id)])
  }

  function shareFile(id, path) {
    var p = String(path || "").trim()
    if (p === "") {
      lastError = "Enter a file path to share"
      return
    }
    runAction("share", id, ["share", String(id), p])
  }

  function sftpVolumes(id) {
    // `browse` (no volume) always fetches fresh credentials, unlike the
    // cache-dependent `volumes` subcommand.
    runAction("sftp-volumes", id, ["sftp", "browse", String(id)])
  }

  function sftpMount(id) {
    runAction("sftp-mount", id, ["sftp", "mount", String(id)])
  }

  function sftpUnmount(id) {
    runAction("sftp-unmount", id, ["sftp", "unmount", String(id)])
  }

  function smsSend(id, number, message) {
    var to = String(number || "").trim()
    var msg = String(message || "").trim()
    if (to === "" || msg === "") {
      lastError = "Enter a number and a message"
      return
    }
    runAction("sms-send", id, [], { cmd: "send_sms", payload: { deviceId: String(id), phoneNumber: to, message: msg } })
  }

  function smsRefresh(id) {
    runAction("sms-refresh", id, ["sms", "conversations", String(id)])
  }

  function mprisAction(id, action) {
    var args = ["mpris", action]
    if (id) args.push("--device", String(id))
    runAction("mpris-" + action, id || "", args)
  }

  function pushClipboard(id) {
    runAction("clipboard", id, id ? ["clipboard", String(id)] : ["clipboard"])
  }

  function replyTo(deviceId, replyId, message) {
    var msg = String(message || "").trim()
    if (msg === "") {
      lastError = "Reply is empty"
      return
    }
    runAction("reply", deviceId, [], { cmd: "notify_reply", payload: { deviceId: String(deviceId), replyId: String(replyId || ""), message: msg } })
  }

  function contactsSync(id) {
    if (contactsUnsupported) {
      lastError = "Contacts need kcd 1.18 or newer"
      return
    }
    runAction("contacts-sync", id, ["contacts", "sync", String(id)])
  }

  function contactsList(id) {
    if (contactsUnsupported) return
    if (actionProc.running) {
      lastError = "Another action is still running"
      return
    }
    contactsBusy = true
    contactsProbed = true
    _pendingAction = "contacts-list"
    _pendingDeviceId = String(id || "")
    _pendingReplyId = ""
    _actionOutput = ""
    lastError = ""
    // Flag BEFORE the positional: urfave/cli stops flag parsing at the
    // first positional, so `list <id> --json` yields the plain table.
    actionProc.command = [root.helperBin, "run", String(root.runCap), "--",
      "kcd", "contacts", "list", "--json", String(id)]
    actionProc.running = true
  }

  function enableDaemon() {
    // Explicit user gesture only — the plugin never enables the service itself.
    // Resolved through the helper like every other invocation (no ambient PATH).
    if (daemonProc.running) return
    lastError = ""
    actionStatus = "Starting kcd…"
    daemonProc.started = false
    daemonProc.running = true
    enableWait.restart()
  }

  // One-line JSON snapshot of backend state for `debugState` IPC probing.
  function debugSnapshot(sharePath) {
    var devs = []
    var list = devices || []
    for (var i = 0; i < list.length; i++) {
      devs.push({ id: String(list[i].id), name: list[i].name, state: list[i].state,
        connected: list[i].connected === true })
    }
    var bats = {}
    for (var id in batteries) {
      bats[id] = { charge: batteries[id].charge, charging: batteries[id].charging === true }
    }
    return JSON.stringify({
      daemon: daemonState, installed: kcdInstalled, version: daemonVersion,
      contactsSupported: contactsSupported, contacts: (contacts || []).length,
      contactsProbed: contactsProbed, contactsAvailable: contactsAvailable,
      devices: devs, batteries: bats,
      primary: primaryDevice ? String(primaryDevice.id) : null,
      browseDir: browseDir, browseCount: (browseEntries || []).length,
      browseBusy: browseBusy, browseTruncated: browseTruncated, replyable: (replyable || []).length,
      sms: (smsList || []).length,
      nowPlaying: nowPlaying ? (String(nowPlaying.title || "") + " — " + String(nowPlaying.artist || "")) : null,
      sharePath: String(sharePath || ""),
      action: actionStatus, error: lastError, doctor: doctorSummary
    })
  }

  function notify(title, body) {
    var t = String(title || "OMAConnect")
    var b = String(body || "")
    var q = (notifyQueue || []).slice()
    for (var i = 0; i < q.length; i++)
      if (q[i].title === t && q[i].body === b) return
    q.push({ title: t, body: b })
    if (q.length > notifyLimit) q = q.slice(q.length - notifyLimit)
    notifyQueue = q
    root.startNotify()
  }

  function startNotify() {
    if (root.notifyRunning) return
    var q = (notifyQueue || []).slice()
    if (q.length === 0) return
    var item = q.shift()
    notifyQueue = q
    root.notifyRunning = true
    notifyProc.started = false
    var cmd = [helperBin, "exec", "--", "timeout", "-k", "1", "3", "notify-send", item.title]
    if (item.body !== "") cmd.push(item.body)
    notifyProc.command = cmd
    notifyProc.running = true
  }

  function dismissToastBySummary(summary) {
    var needle = String(summary || "")
    if (needle === "") return
    Quickshell.execDetached([helperBin, "exec", "--", "timeout", "-k", "1", "3", "qs", "-c", "omarchy", "ipc", "call", "notifications", "dismiss", needle])
  }

  // ---------- watch stream ----------

  function handleWatchLine(line) {
    var event = Model.parseWatchLine(line)
    if (!event || event.malformed) return
    var payload = event.payload || {}
    switch (event.type) {
    case "device.added":
    case "device.connected":
    case "device.disconnected":
    case "device.removed":
    case "pair.accepted":
    case "pair.rejected":
      if (event.type === "pair.accepted" || event.type === "pair.rejected") {
        var next = {}
        for (var k in pendingPairs)
          if (k !== String(event.deviceId)) next[k] = true
        pendingPairs = next
      }
      refreshDevices()
      break
    case "pair.requested":
      notify("Pairing request", deviceName(event.deviceId) + " wants to pair — open OMAConnect to accept")
      refreshDevices()
      break
    case "battery.update":
      // Only track devices we know: the id becomes an object key, and only
      // protocol-shaped IDs are safe keys (see Model.isDeviceId).
      var known = deviceById(event.deviceId)
      if (!known) break
      var all = Object.assign({}, batteries)
      all[known.id] = {
        charge: Model.num(payload, "charge", 0),
        charging: payload.charging === true
      }
      batteries = all
      break
    case "notification": {
      var replyId = Model.str(payload, "requestReplyId", "", 128)
      if (replyId !== "") {
        var entry = {
          deviceId: String(event.deviceId),
          replyId: replyId,
          appName: Model.str(payload, "appName", "Phone", 100),
          title: Model.str(payload, "title", "", 500),
          text: Model.str(payload, "text", "", 2000),
          timestamp: event.timestamp
        }
        var list = ([entry]).concat(replyable || [])
        replyable = list.slice(0, replyableLimit)
      }
      break
    }
    case "notification.canceled":
      // Phone dismissed it — nothing to keep offering a reply for.
      removeReplyable(event.deviceId, Model.str(payload, "id", "", 128))
      break
    case "contacts.updated":
      // Sync round made progress; the vCards phase means the cache changed.
      if (root.contactsUnsupported || actionProc.running) break
      if (String(payload.phase || "") === "vcards" && primaryDevice) {
        contactsList(primaryDevice.id)
      }
      break
    case "share.complete":
      notify("File received", Model.str(payload, "file", "A file", 500) + " saved to phone downloads")
      break
    case "share.url":
      notify("Link shared", Model.str(payload, "url", "", 2000))
      break
    case "share.text":
      notify("Text shared", Model.str(payload, "text", "", 2000).slice(0, 120))
      break
    case "telephony.ringing": {
      var who = Model.str(payload, "contactName", "", 100) || Model.str(payload, "phoneNumber", "Unknown caller", 100)
      notify("Incoming call", who + " — open OMAConnect to mute")
      break
    }
    case "telephony.missed": {
      var missed = Model.str(payload, "contactName", "", 100) || Model.str(payload, "phoneNumber", "Unknown caller", 100)
      notify("Missed call", missed)
      break
    }
    case "sftp.mount": {
      var mountErr = Model.str(payload, "errorMessage", "", 500)
      if (mountErr !== "") notify("SFTP error", mountErr)
      break
    }
    case "sms.incoming": {
      var sms = {
        deviceId: String(event.deviceId),
        sender: Model.str(payload, "sender", "Unknown", 100),
        body: Model.str(payload, "body", "", 2000),
        date: Model.str(payload, "date", "", 64),
        threadId: Model.str(payload, "thread_id", "", 64)
      }
      var threads = ([sms]).concat(smsList || [])
      smsList = threads.slice(0, smsLimit)
      // Watch events also contain historical/outgoing messages. Only kcd can
      // apply NotifyIncoming and its notification filters; never re-notify
      // these events or expose message text through process arguments.
      break
    }
    case "sms.attachment":
      // Attachment watch events are not an authorization to notify either.
      break
    case "mpris.update":
      // Phones can emit dozens of these per second. Throttle, don't
      // restart(): a restarted timer would never fire under a steady stream.
      if (!mprisThrottle.running) mprisThrottle.start()
      break
    default:
      break
    }
  }

  function removeReplyable(deviceId, replyId) {
    if (!replyId) return
    var kept = []
    var list = replyable || []
    for (var i = 0; i < list.length; i++)
      if (String(list[i].replyId) !== String(replyId) || String(list[i].deviceId) !== String(deviceId)) kept.push(list[i])
    replyable = kept
  }

  // User-dismissed: drop one reply card, or the whole list. The phone keeps
  // its own copy; this only clears the desktop offer to reply.
  function dismissReply(deviceId, replyId) {
    removeReplyable(deviceId, replyId)
  }

  function clearReplies() {
    replyable = []
  }

  // ---------- processes ----------

  Process {
    id: statusProc
    running: false
    command: [helperBin, "run", String(runCap), "--", "kcd", "status", "--json"]
    property string _statusError: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Model.parseStatusJson(text)
        if (parsed.ok) {
          // Daemon (re)start resets the capability probe so an upgraded
          // daemon is re-detected without a shell restart.
          if (root.daemonState !== "up") root.contactsProbed = false
          root.daemonState = "up"
          root.kcdInstalled = true
          root.daemonVersion = parsed.version
          root.daemonUptime = parsed.uptimeHuman
          root.deviceCount = parsed.deviceCount
          root.connectedCount = parsed.connectedCount
          // Parseable versions below 1.18 skip the probe outright; 1.18+
          // and "dev" builds (all current releases) go through the
          // capability probe, which also performs the first list load.
          if (Model.parseVersion(parsed.version)
              && !Model.supportsContacts(parsed.version)) {
            root.contactsUnsupported = true
          }
          root.refreshDevices()
          if (!watchProc.running) watchProc.running = true
        } else {
          root.daemonState = "down"
        }
        root.refreshing = false
      }
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: statusProc._statusError = text
    }
    onExited: function(code) {
      // Nonzero exit (or empty output handled above) means the daemon socket
      // is unreachable. Exit 127 with the helper's "command not found" on
      // stderr means kcd itself failed trusted resolution (not installed or
      // untrusted binary) — surfaced as "missing" so the panel shows the
      // install hint instead of the start button.
      if (code === 127 && String(statusProc._statusError || "").indexOf("command not found") >= 0) {
        root.kcdInstalled = false
        root.daemonState = "missing"
      } else if (code !== 0) {
        root.daemonState = "down"
      }
      root.refreshing = false
    }
  }

  Process {
    id: devicesProc
    command: [helperBin, "run", String(runCap), "--", "kcd", "devices", "--json"]
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var parsed = Model.parseDevicesJson(text)
        if (parsed.ok) {
          root.devices = parsed.devices
          root.lastError = ""
          root.refreshMpris()
        } else {
          root.lastError = parsed.error
        }
      }
    }
    onExited: function(code) {
      if (code !== 0) {
        root.daemonState = "down"
        return
      }
      // Opportunistic contacts probe: cheap cached read, once per daemon
      // lifetime (manual Refresh re-lists). Guarded by contactsProbed so an
      // empty address book can't loop via refreshDevices.
      if (!root.contactsUnsupported && !root.contactsProbed && !actionProc.running && !root.contactsBusy
          && root.primaryDevice && Model.isPaired(root.primaryDevice) && root.primaryDevice.connected) {
        root.contactsList(root.primaryDevice.id)
      }
    }
  }

  // `mpris status --json` → array; first entry with a title wins. Empty
  // array (or all entries title-less) means nothing playable right now —
  // distinct from "unknown" so the panel can show "No media playing".
  Process {
    id: mprisProc
    command: [helperBin, "run", String(runCap), "--", "kcd", "mpris", "status", "--json"]
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.nowPlaying = Model.parseMprisStatus(text)
      }
    }
  }

  Process {
    id: watchProc
    // Filtered to the events the panel actually consumes; kcd reconnects by
    // itself if the daemon restarts, with backoff up to 30s. Framed through
    // the helper so a newline-free flood can never pile up in the parser.
    command: [helperBin, "watch", String(watchLineCap), "--", "kcd", "watch", "--json", "--events",
      "device.added,device.connected,device.disconnected,device.removed," +
      "pair.requested,pair.accepted,pair.rejected," +
      "battery.update,notification,notification.canceled," +
      "share.complete,share.url,share.text,telephony.ringing,telephony.missed," +
      "sftp.mount,sms.incoming,sms.attachment,mpris.update,contacts.updated"]
    running: false
    stdout: SplitParser {
      onRead: function(data) { root.handleWatchLine(data) }
    }
    onExited: function(code) {
      // Daemon went away mid-stream: fall back to polling until it is back.
      if (root.daemonState === "up") root.daemonState = "down"
      if (root.daemonState !== "missing") watchRetry.restart()
    }
  }

  Process {
    id: actionProc
    running: false
    stdinEnabled: true
    onStarted: {
      if (root._actionInput !== "") write(root._actionInput + "\n")
      root._actionInput = ""
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root._actionOutput = text
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var err = String(text || "").trim()
        if (err !== "") root.lastError = err.split("\n")[0]
      }
    }
    onExited: function(code) {
      var tag = root._pendingAction
      var devId = root._pendingDeviceId
      var replyId = root._pendingReplyId
      root._pendingAction = ""
      root._pendingDeviceId = ""
      root._pendingReplyId = ""
      root._actionInput = ""
      if (code === 0) {
        root.lastError = ""
        var out = String(root._actionOutput || "").trim()
        if (tag === "pair") root.actionStatus = "Pair request sent — accept on " + root.deviceName(devId)
        else if (tag === "pair-accept") root.actionStatus = "Pairing accepted for " + root.deviceName(devId)
        else if (tag === "unpair") root.actionStatus = "Unpaired " + root.deviceName(devId)
        else if (tag === "ping") root.actionStatus = "Ping sent"
        else if (tag === "findmyphone") root.actionStatus = "Phone is ringing"
        else if (tag === "mute") root.actionStatus = "Call muted"
        else if (tag === "share") root.actionStatus = "File sent"
        else if (tag === "sftp-volumes") root.actionStatus = out !== "" ? out.slice(0, 500) : "No volumes reported"
        else if (tag === "sftp-mount") {
          var mountPath = Model.parseMountPoint(out)
          if (mountPath !== "") {
            root.actionStatus = "Mounted at " + mountPath
            // Open the mount in the default file manager (xdg-open resolves
            // to Nautilus/Thunar/… per the user's defaults). No timeout
            // wrapper: xdg-open runs foreground file managers (Flea,
            // Thunar) in-process and blocks until the window closes, so
            // `timeout 3` killed the manager seconds after opening it.
            // execDetached is fire-and-forget, so a blocking opener cannot
            // wedge the shell; it exits when the window closes.
            Quickshell.execDetached([root.helperBin, "exec", "--", "xdg-open", mountPath])
          } else {
            root.actionStatus = out !== "" ? out.slice(0, 300) : "Mounted"
          }
          root.notify("Phone files", root.actionStatus)
        }
        else if (tag === "sftp-unmount") root.actionStatus = "Unmounted"
        else if (tag === "sms-send") root.actionStatus = "SMS sent"
        else if (tag === "sms-refresh") root.actionStatus = "Conversations requested — incoming messages appear below"
        else if (tag.indexOf("mpris-") === 0) root.refreshMpris()
        else if (tag === "clipboard") root.actionStatus = "Clipboard pushed to phone"
        else if (tag === "reply") {
          root.actionStatus = "Reply sent"
          // The reply went out; drop just that card so other pending
          // notifications stay answerable.
          if (replyId !== "") root.removeReplyable(devId, replyId)
        }
        else if (tag === "contacts-list") {
          var parsed = Model.parseContactsJson(out)
          root.contactsBusy = false
          root.contactsLoaded = true
          if (parsed.ok) {
            root.contacts = parsed.contacts
            root.contactsEmptyHint = !!parsed.empty
            root.contactsUnsupported = false
            root.contactsAvailable = true
            root.actionStatus = parsed.contacts.length > 0
              ? String(parsed.contacts.length) + " contacts"
              : "No contacts cached — Sync first"
          } else {
            root.lastError = parsed.error
          }
        }
        else if (tag === "contacts-sync") {
          root.actionStatus = "Contacts sync requested — list refreshes automatically"
          if (root.primaryDevice) root.contactsList(root.primaryDevice.id)
        }
        root.refreshDevices()
      } else {
        // Exit 3 is the framing helper's overflow signal (see
        // bin/omaconnect-exec): backend output exceeded safety limits.
        if (code === 3) root.lastError = "Backend output exceeded safety limits — action dropped"
        else if (!root.lastError) root.lastError = "Action failed (exit " + code + ")"
        if (tag === "contacts-list") {
          root.contactsBusy = false
          // Pre-1.18 daemons have no `contacts` subcommand: surface the
          // hint once and hide the contacts UI; the panel keeps manual
          // number entry. Anything else stays transient (Refresh retries).
          if (Model.isContactsUnsupportedError(root._actionOutput, root.lastError)) {
            root.contactsUnsupported = true
            root.contactsAvailable = false
            root.lastError = "Contacts need kcd 1.18 or newer"
          }
        }
        if (tag === "pair") {
          var next = {}
          for (var k in root.pendingPairs)
            if (k !== String(devId)) next[k] = true
          root.pendingPairs = next
        }
      }
    }
  }

  // `ls -p` marks directories with a trailing slash; that is the whole
  // protocol. Newline-containing file names won't round-trip — accepted
  // v1 limitation, shared with most shell listings.
  Process {
    id: browseProc
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var dir = String((browseProc.command || []).slice(-1)[0] || "")
        var entries = []
        var truncated = false
        var lines = String(text || "").split("\n")
        for (var i = 0; i < lines.length; i++) {
          if (entries.length >= root.browseLimit) {
            truncated = true
            break
          }
          var line = lines[i]
          if (line === "") continue
          var isDir = line.charAt(line.length - 1) === "/"
          var name = isDir ? line.slice(0, -1) : line
          if (name === "") continue
          entries.push({ name: name, isDir: isDir, path: root.joinPath(dir, name) })
        }
        root.browseDir = dir
        root.browseEntries = entries
        root.browseTruncated = truncated
        root.browseBusy = false
        root.lastError = ""
      }
    }
    onExited: function(code) {
      root.browseBusy = false
      if (code !== 0) {
        root.lastError = "Cannot list " + String((browseProc.command || []).slice(-1)[0] || "")
      }
    }
  }

  Process {
    id: doctorProc
    command: [helperBin, "run", String(runCap), "--", "kcd", "doctor"]
    running: false
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var lines = String(text || "").split("\n")
        var missing = []
        for (var i = 0; i < lines.length; i++) {
          var row = Model.parseDoctorLine(lines[i])
          if (row && !row.ok && row.name.toLowerCase().indexOf("daemon") !== 0
              && row.name.toLowerCase().indexOf("config") !== 0
              && row.name.toLowerCase().indexOf("cert") !== 0) missing.push(row.name)
        }
        root.doctorSummary = missing.length > 0 ? ("Missing: " + missing.join(", ")) : ""
      }
    }
  }

  Timer {
    id: enableWait
    interval: 4000
    repeat: false
    onTriggered: {
      root.actionStatus = ""
      root.refresh()
    }
  }

  Timer {
    id: watchRetry
    interval: 15000
    repeat: false
    onTriggered: {
      if (root.daemonState !== "missing" && !watchProc.running) {
        root.refresh()
      }
    }
  }

  Timer {
    id: pollTimer
    interval: root.refreshIntervalSec * 1000
    repeat: true
    running: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    id: mprisThrottle
    interval: 1000
    repeat: false
    onTriggered: root.refreshMpris()
  }

  Timer {
    id: statusClear
    interval: 8000
    repeat: false
    onTriggered: {
      root.actionStatus = ""
    }
  }

  Process {
    id: daemonProc
    property bool started: false
    command: [helperBin, "exec", "--", "timeout", "-k", "1", "10", "systemctl", "--user", "enable", "--now", "kcd"]
    onStarted: started = true
    onExited: function(code) {
      if (code !== 0) {
        root.lastError = "Could not start kcd"
        root.actionStatus = ""
      }
    }
    onRunningChanged: function() {
      if (!daemonProc.running && !daemonProc.started) {
        root.lastError = "Could not start kcd"
        root.actionStatus = ""
      }
    }
  }

  Process {
    id: notifyProc
    property bool started: false
    onStarted: started = true
    onExited: function() {
      root.notifyRunning = false
      root.startNotify()
    }
    onRunningChanged: function() {
      if (!notifyProc.running && !notifyProc.started && root.notifyRunning) {
        root.notifyRunning = false
        root.startNotify()
      }
    }
  }

  onActionStatusChanged: if (actionStatus !== "") statusClear.restart()

  Component.onCompleted: doctorProc.running = true
}
