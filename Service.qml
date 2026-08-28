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

  // ------------------------------------------------------------ raw parsing

  // Read the shares file as raw JSON and hand each entry to applyRawShares
  // so v1 passwords can be migrated. The FileView text is still the only
  // config source; this just re-parses it without Model.parseSharesFile's
  // password stripping.
  function reloadSharesFromText(text) {
    var parsed
    try { parsed = JSON.parse(String(text || "").trim()) } catch (e) { applyShares([]); return }
    var list = Array.isArray(parsed) ? parsed : (parsed && Array.isArray(parsed.shares) ? parsed.shares : [])
    applyRawShares(list)
  }

  // ------------------------------------------------------------- persistence

  // Shares never carry passwords past this point; persist() can serialize
  // them as-is. The file is written by persistProc, which creates it with
  // 0600 from birth (umask 077 + symlink refusal), so no credential-adjacent
  // window and no pathname-only chmod afterwards.
  function persist() {
    persistProc.text = JSON.stringify({ version: 1, shares: shares }, null, 2) + "\n"
    persistProc.running = false   // reset if somehow still running
    persistProc.running = true
  }

  function applyShares(list) {
    shares = list
    // Config just arrived/changed: honor fresh auto-mount flags promptly
    // instead of waiting for the next slow retry tick.
    scheduleAutoMount()
  }

  // Version-1 config persisted passwords in shares.json. On load, move each
  // stored password into the keyring (stdin-only), keep only the
  // credential-free share in the model, and rewrite the file once.
  function applyRawShares(rawList) {
    var out = []
    var dirty = false
    for (var i = 0; i < rawList.length; i++) {
      var split = Model.splitV1Share(rawList[i])
      if (!split.share) continue
      out.push(split.share)
      if (split.hadPassword) {
        dirty = true
        if (split.share.user !== "") storeCredential(split.share, split.password)
      }
    }
    applyShares(out)
    if (dirty) persist()
  }

  function addShare(fields) {
    var parts = Model.splitFormShare(fields)
    if (!parts.share) return "Server and share are required"
    // Reuse an existing id so editing the same target updates in place.
    var next = null
    for (var i = 0; i < shares.length; i++) {
      if (shares[i].id === parts.share.id) {
        next = shares.slice()
        next[i] = parts.share
        break
      }
    }
    if (next === null) next = shares.concat([parts.share])
    shares = next
    // The keyring entry must exist by the time the next mount (manual or
    // auto) runs, so seed it before persisting; persist then scheduleAutoMount.
    if (parts.password !== "" && parts.share.user !== "")
      storeCredential(parts.share, parts.password)
    persist()
    scheduleAutoMount()
    return ""
  }

  // Write the password into the session keyring under gvfs's lookup
  // attributes. It reaches secret-tool over stdin only (stdinEnabled), never
  // argv and never the share model.
  function storeCredential(share, password) {
    if (share.user === "" || password === "") return
    credentialProc.user = share.user
    credentialProc.server = share.server
    credentialProc.domain = share.domain
    credentialProc.label = "SMB " + share.server + "/" + share.share + " (" + share.user + ")"
    credentialProc.secret = password
    credentialProc.running = false
    credentialProc.running = true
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
    // The password is fetched from the session keyring inside the bash
    // command (secret-tool lookup) — it never enters the QML process after
    // addShare, is never on argv, and never travels in the URI. A stored
    // password is (re)stored on mount to keep gvfs's expected attributes
    // populated after keyring changes; the URI stays credential-free.
    mountProc.command = ["bash", "-c",
      "set -o noglob\n" +
      "pw=$(secret-tool lookup \\\n" +
      "  xdg:schema org.gnome.keyring.NetworkPassword \\\n" +
      "  user \"$3\" server \"$4\" protocol smb${5:+ domain \"$5\"} 2>/dev/null) || pw=\"\"\n" +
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
    // Bound the stream before QML ever sees it: a hostile share can emit an
    // unbounded listing, and StdioCollector would otherwise buffer it all
    // inside the shell process. head caps the payload at 128 KiB and closes
    // the pipe, so ls dies on SIGPIPE instead of streaming forever.
    // Report ls's status, not the pipeline's. A pipeline exits with its last
    // command's status, and head succeeds whether or not ls did, so a failed
    // listing arrived as exitCode 0 with empty stdout - indistinguishable from
    // an empty directory, with the real message stranded in stderr. 141 is ls
    // being SIGPIPEd by head closing at the cap above, which is the truncation
    // working as designed rather than a failure.
    lsProc.command = ["bash", "-c",
      "ls -1Ap -- \"$1/$2\" | head -c " + (128 * 1024) + "\n" +
      "st=${PIPESTATUS[0]}\n" +
      "[ \"$st\" -eq 141 ] && st=0\n" +
      "exit \"$st\"", "--", dir, ""]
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
    // Raw JSON (not Model.parseSharesFile) so v1-persisted passwords are
    // visible exactly once: migrated to the keyring, then the file is
    // rewritten credential-free by persist().
    onLoaded: root.reloadSharesFromText(text())
    onLoadFailed: root.applyShares([])
  }

  Timer {
    interval: 800
    running: true
    repeat: false
    onTriggered: configFile.reload()
  }

  // Write the shares file ourselves: `umask 077` + mktemp inside the config
  // dir gives the file 0600 from birth, an explicit -L/-f test refuses to
  // follow a planted symlink at the target path, and rename keeps the swap
  // atomic. No delayed pathname chmod remains to be raced. The payload
  // travels over stdin as lines terminated by a sentinel marker — the same
  // line-based stdin pattern the stock shell plugins use.
  Process {
    id: persistProc
    property string text: ""
    stdinEnabled: true
    command: ["bash", "-c",
      "set -o noglob; umask 077\n" +
      "cfg=\"$1\"; dir=\"$2\"\n" +
      "mkdir -p \"$dir\"\n" +
      "if [ -L \"$cfg\" ] || { [ -e \"$cfg\" ] && [ ! -f \"$cfg\" ]; }; then\n" +
      "  echo 'refusing unsafe config path' >&2; exit 1\n" +
      "fi\n" +
      "tmpdir=$(mktemp -d \"$dir/.write.XXXXXX\") || exit 1\n" +
      "trap 'rm -rf -- \"$tmpdir\"' EXIT\n" +
      "while IFS= read -r line; do\n" +
      "  [ \"$line\" = '__OMARCHY_SMB_EOF__' ] && break\n" +
      "  printf '%s\\n' \"$line\" >> \"$tmpdir/out\" || exit 1\n" +
      "done\n" +
      "mv -f -- \"$tmpdir/out\" \"$cfg\"\n" +
      "rm -rf -- \"$tmpdir\"\n" +
      "trap - EXIT", "--",
      root.configPath, root.configDir]
    // Sentinel-terminated lines; the JSON payload cannot contain a bare
    // sentinel line of its own.
    onStarted: { write(text + "__OMARCHY_SMB_EOF__\n"); text = "" }
  }

  // Seed the password for one share into the session keyring. secret-tool
  // reads the value from stdin; the argument list carries only the public
  // attributes gvfs looks up by.
  Process {
    id: credentialProc
    property string user: ""
    property string server: ""
    property string domain: ""
    property string label: ""
    property string secret: ""
    stdinEnabled: true
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: if (text.trim() !== "") console.warn("smb: keyring store failed:", Model.elideError(text))
    }
    command: ["bash", "-c",
      "set -o noglob\n" +
      "[ -n \"$2\" ] || { read -r _ || true; exit 0; }\n" +
      "IFS= read -r pw || true\n" +
      "[ -n \"$pw\" ] || exit 0\n" +
      "printf %s \"$pw\" | secret-tool store --label \"$1\" \\\n" +
      "  xdg:schema org.gnome.keyring.NetworkPassword \\\n" +
      "  user \"$2\" server \"$3\" protocol smb${4:+ domain \"$4\"}", "--",
      credentialProc.label, credentialProc.user, credentialProc.server, credentialProc.domain]
    onStarted: { write(secret + "\n"); secret = "" }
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
    stdout: StdioCollector { id: mountStdout; waitForEnd: true }
    stderr: StdioCollector { id: mountStderr; waitForEnd: true }
    command: []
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

  // Where the next scan starts. Without it every scan restarts at index 0, so a
  // share that can never mount is picked on every tick and no share after it is
  // ever attempted.
  property int autoMountCursor: 0

  function runAutoMountScan() {
    if (root.busyKey !== "") return
    var n = root.shares.length
    if (n === 0) return
    // Still one attempt per scan - busyKey serializes the rest, which is what
    // the break was for - but resuming where the last one left off so the slot
    // rotates instead of sticking.
    for (var k = 0; k < n; k++) {
      var i = (root.autoMountCursor + k) % n
      var share = root.shares[i]
      if (share.autoMount && !root.isShareMounted(share)) {
        root.autoMountCursor = (i + 1) % n
        root.mount(share, true)
        return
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
      // Clear the in-progress message too. The status line renders actionStatus
      // in preference to lastError, so leaving "Mounting X…" set means the
      // timeout is never seen: the spinner stops and the panel sits on a stale
      // message indefinitely, because actionStatusTimer is only started by the
      // paths that actually complete.
      root.actionStatus = ""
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
