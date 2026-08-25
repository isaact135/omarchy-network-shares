import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import "Model.js" as Model

// State holder for the SMB Shares plugin: persisted share definitions,
// live gvfs mount detection, mount/unmount/browse process management,
// and best-effort auto-mounting.
Item {
  id: root

  property var settings: ({})

  // ------------------------------------------------------------- public state
  property var shares: []
  property var mountedEntries: []
  readonly property int mountedCount: {
    var n = 0
    for (var i = 0; i < shares.length; i++) {
      if (Model.isMounted(mountedEntries, shares[i])) n++
    }
    return n
  }
  property string busyKey: ""        // "mount:<id>" | "unmount:<id>" | "browse"
  // busyKey of the op the watchdog most recently declared dead; its proc's
  // late onExited is dropped so it can't overwrite a newer operation's
  // status. Cleared whenever a new op takes over.
  property string opTimedOut: ""
  property string actionStatus: ""
  property string lastError: ""

  // Browser state for the expanded share.
  property string browseShareId: ""
  property string browsePath: ""
  property var browseEntries: []
  property bool browseLoading: false
  property string browseError: ""

  readonly property int refreshIntervalSec: intSetting("refreshIntervalSec", 5, 2, 120)
  readonly property int autoRetrySec: intSetting("autoRetrySec", 60, 15, 3600)
  readonly property bool busy: busyKey !== ""

  // Bash's $UID is not exported, so Quickshell.env("UID") is always empty;
  // resolve the real uid once and fall back through it explicitly.
  property string resolvedUid: ""
  readonly property string runtimeDir: Quickshell.env("XDG_RUNTIME_DIR")
    || (resolvedUid !== "" ? "/run/user/" + resolvedUid : "")
  readonly property string fuseRoot: runtimeDir + "/gvfs"
  readonly property string configDir: Quickshell.env("HOME") + "/.config/omarchy/smb"
  readonly property string configPath: configDir + "/shares.json"

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function intSetting(name, fallback, min, max) {
    var n = parseInt(String(setting(name, fallback)), 10)
    if (!isFinite(n)) n = fallback
    return Math.max(min, Math.min(max, n))
  }

  function shareById(id) {
    for (var i = 0; i < shares.length; i++) {
      if (shares[i].id === id) return shares[i]
    }
    return null
  }

  function isShareMounted(share) {
    return Model.isMounted(mountedEntries, share)
  }

  function fusePathFor(share) {
    var entry = Model.mountedEntryFor(mountedEntries, share)
    return entry ? fuseRoot + "/" + entry.dir : ""
  }

  function fullBrowsePath(share) {
    if (!share) return ""
    var base = fusePathFor(share)
    if (base === "") return ""
    return browsePath === "" ? base : base + "/" + browsePath
  }

  // Absolute fuse path of the directory the browser wants right now, or ""
  // when nothing is being browsed. This — not what an in-flight ls was told —
  // is the single source of truth for whether a result is still relevant.
  function currentBrowseDir() {
    var share = shareById(browseShareId)
    return share ? fullBrowsePath(share) : ""
  }

  // ------------------------------------------------------------- persistence

  function persist() {
    var payload = { version: 1, shares: shares }
    configFile.setText(JSON.stringify(payload, null, 2) + "\n")
    // setText is async; chmod immediately would race the file into existence.
    chmodTimer.restart()
  }

  function applyShares(list) {
    shares = list
    // Config just arrived/changed: honor fresh auto-mount flags promptly
    // instead of waiting for the next slow retry tick.
    scheduleAutoMount()
  }

  function addShare(fields) {
    var share = Model.normalizeShare(fields)
    if (!share) return "Server and share are required"
    // Reuse an existing id so editing the same target updates in place.
    for (var i = 0; i < shares.length; i++) {
      if (shares[i].id === share.id) {
        var copy = shares.slice()
        copy[i] = share
        shares = copy
        persist()
        scheduleAutoMount()
        return ""
      }
    }
    shares = shares.concat([share])
    persist()
    scheduleAutoMount()
    return ""
  }

  function removeShare(id) {
    var next = []
    for (var i = 0; i < shares.length; i++) {
      if (shares[i].id !== id) next.push(shares[i])
    }
    shares = next
    if (browseShareId === id) closeBrowser()
    persist()
  }

  // ------------------------------------------------------------- mounting

  function refreshMounted() {
    if (mountsProc.running) return
    mountsProc.running = true
  }

  function mount(share, silent) {
    if (!share || busyKey !== "") return
    if (isShareMounted(share)) return
    lastError = ""
    if (!silent) actionStatus = "Mounting " + share.label + "…"
    busyKey = "mount:" + share.id
    opTimedOut = ""
    opWatchdog.restart()
    mountProc.shareId = share.id
    mountProc.silent = silent === true
    // Passwords cannot travel in the URI (gvfs neither decodes percent-
    // encoding in userinfo nor tolerates raw special chars), so they are
    // seeded into the session keyring under gvfs's exact lookup attributes
    // (schema org.gnome.keyring.NetworkPassword + user/server[/domain]/
    // protocol) and the mount uses a credential-free URI. The password
    // reaches secret-tool over stdin only.
    mountProc.password = (share.user !== "" && share.password !== "") ? share.password : ""
    mountProc.command = ["bash", "-c",
      "IFS= read -r pw || true\n" +
      "if [ -n \"$pw\" ]; then\n" +
      "  printf %s \"$pw\" | secret-tool store --label \"$2\" \\\n" +
      "    xdg:schema org.gnome.keyring.NetworkPassword \\\n" +
      "    user \"$3\" server \"$4\" protocol smb${5:+ domain \"$5\"}\n" +
      "fi\n" +
      "exec gio mount \"$1\"", "--",
      Model.buildSmbUri(share.server, share.share, share.domain, share.user),
      "SMB " + share.server + "/" + share.share + (share.user !== "" ? " (" + share.user + ")" : ""),
      share.user, share.server, share.domain]
    mountProc.exec(mountProc.command)
  }

  function unmount(share) {
    if (!share || busyKey !== "") return
    var fusePath = fusePathFor(share)
    if (fusePath === "") return
    actionStatus = "Unmounting " + share.label + "…"
    busyKey = "unmount:" + share.id
    opTimedOut = ""
    opWatchdog.restart()
    unmountProc.shareId = share.id
    // Prefer the fuse path (exact mount); fall back to the bare URI form.
    unmountProc.command = ["bash", "-c", "gio mount -u \"$1\" 2>/dev/null || exec gio mount -u \"$2\"", "--", fusePath, Model.buildSmbUri(share.server, share.share)]
    unmountProc.exec(unmountProc.command)
  }

  function toggleMount(share) {
    if (!share) return
    if (isShareMounted(share)) unmount(share)
    else mount(share, false)
  }

  // ------------------------------------------------------------- browsing

  function openBrowser(share, path) {
    browseShareId = share.id
    browsePath = path || ""
    listBrowseDir()
  }

  function closeBrowser() {
    browseShareId = ""
    browsePath = ""
    browseEntries = []
    browseError = ""
    browseLoading = false
  }

  function navigateBrowser(path) {
    browsePath = path
    // Drop the old directory's rows at once: showing them under the new
    // path reads as corruption, and an empty list with the loading state
    // is the honest picture until the fresh listing lands. (The panel
    // clamps its cursor via onBrowseEntriesChanged.)
    browseEntries = []
    listBrowseDir()
  }

  function upBrowser() {
    navigateBrowser(Model.parentPath(browsePath))
  }

  function listBrowseDir() {
    var dir = currentBrowseDir()
    if (dir === "") {
      closeBrowser()
      return
    }
    // Serialize: a Process command is immutable mid-run, so re-issuing while
    // one is running would be dropped. That is safe now — requestedDir lets
    // onExited tell stale results from fresh ones and fetch whatever the
    // browser wants by then.
    if (lsProc.running) return
    browseLoading = true
    browseError = ""
    busyKey = "browse"
    opTimedOut = ""
    opWatchdog.restart()
    lsProc.requestedDir = dir
    lsProc.command = ["bash", "-c", "ls -1Ap -- \"$1/$2\"", "--", dir, ""]
    lsProc.exec(lsProc.command)
  }

  function openInFiles(share, subPath) {
    if (!share) return
    var base = fusePathFor(share)
    if (base === "") return
    var target = subPath ? base + "/" + subPath : base
    Quickshell.execDetached(["uwsm-app", "--", "nautilus", target])
  }

  function openFile(share, name) {
    if (!share) return
    var dir = fullBrowsePath(share)
    if (dir === "" || !name) return
    Quickshell.execDetached(["xdg-open", dir + "/" + name])
  }

  // ------------------------------------------------------------- processes

  Process {
    id: mkdirProc
    command: ["mkdir", "-p", root.configDir]
    running: true
  }

  FileView {
    id: configFile
    path: root.configPath
    watchChanges: true
    atomicWrites: true
    printErrors: false
    onLoaded: root.applyShares(Model.parseSharesFile(text()))
    onLoadFailed: root.applyShares([])
  }

  Timer {
    interval: 800
    running: true
    repeat: false
    onTriggered: configFile.reload()
  }

  // Keep the config owner-only; FileView writes with default umask.
  Process {
    id: chmodProc
    command: ["chmod", "600", root.configPath]
  }

  Timer {
    id: chmodTimer
    interval: 250
    repeat: false
    onTriggered: chmodProc.running = true
  }

  Process {
    id: mountsProc
    // Path resolved inside bash so startup ordering (uid lookup) can never
    // leave this polling the wrong directory.
    command: ["bash", "-c", "ls -1 \"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/gvfs\" 2>/dev/null || true"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.mountedEntries = Model.parseGvfsListing(text)
    }
  }

  Process {
    id: uidProc
    command: ["bash", "-c", "id -u"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.resolvedUid = text.trim()
    }
  }

  Process {
    id: mountProc
    property string shareId: ""
    property bool silent: false
    property string password: ""
    stdinEnabled: true
    stdout: StdioCollector { id: mountStdout; waitForEnd: true }
    stderr: StdioCollector { id: mountStderr; waitForEnd: true }
    command: []
    onStarted: { write(password + "\n"); password = "" }
    onExited: function(exitCode) {
      if (shareId !== "" && ("mount:" + shareId) === root.opTimedOut) return
      opWatchdog.stop()
      var share = shareById(shareId)
      var errText = String(mountStderr.text || "")
      var outText = String(mountStdout.text || "")
      busyKey = ""
      if (exitCode === 0) {
        lastError = ""
        if (!silent && share) actionStatus = "Mounted " + share.label
        actionStatusTimer.restart()
      } else {
        var message = Model.elideError(errText || outText || "Mount failed")
        if (!silent) {
          lastError = message
          actionStatus = ""
        } else {
          // Auto-mount retries stay quiet; the row simply stays unmounted.
          console.warn("smb: automount failed for", shareId, message)
        }
      }
      refreshMounted()
    }
  }

  Process {
    id: unmountProc
    property string shareId: ""
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (text.trim() !== "") root.lastError = Model.elideError(text)
    }
    onExited: function(exitCode) {
      if (shareId !== "" && ("unmount:" + shareId) === root.opTimedOut) return
      opWatchdog.stop()
      busyKey = ""
      var share = shareById(shareId)
      if (exitCode === 0) {
        lastError = ""
        if (share) actionStatus = "Unmounted " + share.label
        actionStatusTimer.restart()
        if (browseShareId === shareId) closeBrowser()
      }
      refreshMounted()
    }
  }

  Process {
    id: lsProc
    // What the in-flight run was asked for; compared against
    // currentBrowseDir() on completion to detect stale results.
    property string requestedDir: ""
    stdout: StdioCollector { id: lsStdout; waitForEnd: true }
    stderr: StdioCollector { id: lsStderr; waitForEnd: true }
    onExited: function(exitCode) {
      if (requestedDir !== "" && "browse" === root.opTimedOut) {
        requestedDir = ""
        return
      }
      opWatchdog.stop()
      busyKey = ""
      var wanted = root.currentBrowseDir()
      var navigated = wanted !== "" && requestedDir !== wanted
      requestedDir = ""
      if (navigated) {
        // This result belongs to a directory the user already left.
        // Fetch the one that is open now instead of painting it under
        // the new path header.
        root.listBrowseDir()
        return
      }
      if (wanted === "") return  // browser closed mid-flight: drop quietly
      browseLoading = false
      if (exitCode === 0) {
        browseEntries = Model.parseListing(lsStdout.text)
        browseError = ""
      } else {
        browseEntries = []
        browseError = Model.elideError(lsStderr.text || "Could not list directory", 120)
      }
    }
  }

  Timer {
    id: actionStatusTimer
    interval: 2400
    repeat: false
    onTriggered: root.actionStatus = ""
  }

  // Slow ambient poll keeps the bar icon honest while the panel is closed;
  // the panel runs its own faster poll while open.
  Timer {
    interval: 20000
    repeat: true
    running: true
    triggeredOnStart: true
    onTriggered: root.refreshMounted()
  }

  function runAutoMountScan() {
    if (root.busyKey !== "") return
    for (var i = 0; i < root.shares.length; i++) {
      var share = root.shares[i]
      if (share.autoMount && !root.isShareMounted(share)) {
        root.mount(share, true)
        break  // one attempt per scan; busyKey serializes the rest
      }
    }
  }

  // Prompt follow-through: a freshly toggled flag mounts within seconds,
  // not on the next slow retry tick.
  function scheduleAutoMount() {
    autoMountSoon.restart()
  }

  Timer {
    id: autoMountSoon
    interval: 1500
    repeat: false
    onTriggered: root.runAutoMountScan()
  }

  Timer {
    id: autoMountTimer
    interval: root.autoRetrySec * 1000
    repeat: true
    running: true
    onTriggered: root.runAutoMountScan()
  }

  // A wedged gio (dead server, dropped Tailscale) must not hold busyKey
  // forever and freeze every later mount, manual or automatic.
  Timer {
    id: opWatchdog
    interval: 45000
    repeat: false
    onTriggered: {
      if (root.busyKey === "") return
      var timedOut = root.busyKey
      console.warn("smb: operation timed out:", timedOut)
      root.opTimedOut = timedOut
      root.busyKey = ""
      if (timedOut === "browse") {
        root.browseLoading = false
        root.browseError = "Operation timed out"
      }
      root.lastError = "Operation timed out"
      // Kill whichever proc is wedged so a dead `gio`/`ls` does not linger
      // holding its pipe. Late onExited is dropped via opTimedOut.
      if (mountProc.running) mountProc.running = false
      if (unmountProc.running) unmountProc.running = false
      if (lsProc.running) lsProc.running = false
      root.refreshMounted()
    }
  }

  // gvfsd-fuse bridges gvfs mounts to /run/user/$UID/gvfs. Without it,
  // mounts succeed invisibly (gio mount -l shows them) but no filesystem
  // path ever appears — which reads as "connect hangs forever". Some
  // sessions lack the autostart entry, so claim it ourselves.
  function ensureFuseBridge() {
    Quickshell.execDetached(["bash", "-c",
      "pgrep -x gvfsd-fuse >/dev/null && exit 0\n" +
      "export XDG_RUNTIME_DIR=\"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}\"\n" +
      "mkdir -p \"$XDG_RUNTIME_DIR/gvfs\"\n" +
      "exec /usr/lib/gvfsd-fuse -f \"$XDG_RUNTIME_DIR/gvfs\""])
  }

  Component.onCompleted: {
    ensureFuseBridge()
    refreshMounted()
  }
}
