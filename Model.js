// Pure helpers for the SMB Shares plugin. No state, no imports — keep every
// function Node-testable so the parsing rules can be verified outside QML.

// ------------------------------------------------------------- share config

function normalizeShare(raw) {
  if (!raw || typeof raw !== "object") return null
  var server = String(raw.server || "").trim()
  var share = String(raw.share || "").trim()
  if (server === "" || share === "") return null
  return {
    id: String(raw.id || "").trim() || slug(server + "-" + share),
    label: String(raw.label || "").trim() || share,
    server: server,
    share: share,
    domain: String(raw.domain || "").trim(),
    user: String(raw.user || "").trim(),
    // Never retained: credentials live only in the session keyring.
    autoMount: raw.autoMount === true
  }
}

// Parse a share as the UI form supplies it (may carry a plaintext password),
// then split it into the persistable share definition plus the credential.
// Only the credential-less half is ever written to shares.json.
function splitFormShare(raw) {
  var share = normalizeShare(raw)
  if (!share) return { share: null, password: "" }
  return { share: share, password: String(raw.password || "") }
}

// v1 config used to persist "password" alongside the share. normalizeShare
// drops it from the returned object; stripV1Password carries it out of band
// so the loader can migrate it into the keyring and rewrite the file, while
// the persisted model stays credential-free.
function splitV1Share(raw) {
  if (!raw || typeof raw !== "object") return { share: null, password: "", hadPassword: false }
  var had = raw.password !== undefined && raw.password !== null && String(raw.password) !== ""
  var share = normalizeShare(raw)
  return { share: share, password: had ? String(raw.password) : "", hadPassword: had }
}

function parseSharesFile(raw) {
  var text = String(raw || "").trim()
  if (text === "") return []
  var parsed
  try { parsed = JSON.parse(text) } catch (e) { return [] }
  var list = Array.isArray(parsed) ? parsed : (parsed && Array.isArray(parsed.shares) ? parsed.shares : [])
  var out = []
  for (var i = 0; i < list.length; i++) {
    var share = normalizeShare(list[i])
    if (share) out.push(share)
  }
  return out
}

function slug(text) {
  return String(text || "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 48) || "share"
}

function shareSubtitle(share) {
  if (!share) return ""
  var auth = ""
  if (share.domain) auth = share.domain + ";"
  if (share.user) auth += share.user + "@"
  return "//" + auth + share.server + "/" + share.share
}

// Return an existing share that would collide with `candidate` when saving
// (ignoring the share being edited, `originalId`), or null if safe. Checks
// both derived id equality and case-insensitive server+share target equality
// so neither adding nor editing can silently overwrite or merge another record.
function findConflictingShare(shares, candidate, originalId) {
  if (!candidate) return null
  var list = Array.isArray(shares) ? shares : []
  var replaceId = String(originalId || "")
  for (var i = 0; i < list.length; i++) {
    var existing = list[i]
    if (!existing) continue
    if (replaceId !== "" && existing.id === replaceId) continue
    if (existing.id === candidate.id) return existing
    if (sameToken(existing.server, candidate.server) && sameToken(existing.share, candidate.share))
      return existing
  }
  return null
}

// Compute the updated shares array for an add or edit without mutating the
// input. Returns { conflict: existingShare, shares: null } if another saved
// share already owns the destination id or server+share target.
function saveShareList(shares, candidate, originalId) {
  var list = Array.isArray(shares) ? shares : []
  var conflict = findConflictingShare(list, candidate, originalId)
  if (conflict) return { conflict: conflict, shares: null }
  var replaceId = String(originalId || "")
  var next = []
  var replaced = false
  for (var i = 0; i < list.length; i++) {
    var existing = list[i]
    if (replaceId !== "" && existing && existing.id === replaceId) {
      next.push(candidate)
      replaced = true
    } else {
      next.push(existing)
    }
  }
  if (!replaced) next.push(candidate)
  return { conflict: null, shares: next }
}

// smb URI as gvfs addresses it. Credentials never go in the URI — passwords
// live in the session keyring under gvfs's lookup attributes (see Service).
// Only the share segment is percent-encoded; userinfo stays raw because gvfs
// treats it literally.
function buildSmbUri(server, share, domain, user) {
  var auth = ""
  if (domain) auth = String(domain) + ";"
  if (user) auth += String(user)
  return "smb://" + (auth ? auth + "@" : "") + String(server) + "/" + encodeURIComponent(String(share))
}

// ---------------------------------------------------------- gvfs mount state

// gvfs fuse entries look like:
//   smb-share:server=NAS,share=media
//   smb-share:server=nas,share=media,domain=WORKGROUP,user=bob
// Token order varies, so parse generic key=value pairs.
function parseGvfsEntry(name) {
  var text = String(name || "").trim()
  if (text.indexOf("smb-share:") !== 0) return null
  var parts = text.substr("smb-share:".length).split(",")
  var entry = { dir: text, server: "", share: "", domain: "", user: "" }
  for (var i = 0; i < parts.length; i++) {
    var eq = parts[i].indexOf("=")
    if (eq < 0) continue
    var key = parts[i].substr(0, eq)
    // Only the credential tokens gvfs is known to emit; anything unexpected
    // is not part of the mount identity and must not leak into the model.
    if (key !== "server" && key !== "share" && key !== "domain" && key !== "user") continue
    entry[key] = parts[i].substr(eq + 1)
  }
  if (entry.server === "" || entry.share === "") return null
  return entry
}

function parseGvfsListing(raw) {
  var lines = String(raw || "").split("\n")
  var out = []
  for (var i = 0; i < lines.length; i++) {
    var entry = parseGvfsEntry(lines[i])
    if (entry) out.push(entry)
  }
  return out
}

function sameToken(a, b) {
  return String(a || "").toLowerCase() === String(b || "").toLowerCase()
}

// One mount per server+share is all gvfs keeps, but the same target mounted
// under different credentials still appears as distinct fuse names. When the
// config pins a user, prefer the entry whose user matches so fusePathFor
// lands on the exact mount; otherwise any entry for the target counts.
function entryMatches(entry, share) {
  if (!entry || !share) return false
  return sameToken(entry.server, share.server) && sameToken(entry.share, share.share)
}

function mountedEntryFor(entries, share) {
  var list = Array.isArray(entries) ? entries : []
  var fallback = null
  for (var i = 0; i < list.length; i++) {
    var entry = list[i]
    if (!entryMatches(entry, share)) continue
    if (share.user !== "" && sameToken(entry.user, share.user)) return entry
    if (fallback === null) fallback = entry
  }
  return fallback
}

function isMounted(entries, share) {
  return mountedEntryFor(entries, share) !== null
}

// --------------------------------------------------------------- browsing

// Caps applied to remote-controlled listings before they reach QML: the
// stream is also byte-bounded in Service.qml, these bounds defend the model
// itself against unbounded memory growth from a hostile share.
var MAX_LIST_ENTRIES = 5000
var MAX_NAME_LENGTH = 256

// `ls -1Ap` output: names one per line, directories carry a trailing "/".
function parseListing(raw) {
  var lines = String(raw || "").split("\n")
  var dirs = []
  var files = []
  for (var i = 0; i < lines.length && dirs.length + files.length < MAX_LIST_ENTRIES; i++) {
    var name = lines[i]
    if (name === "") continue
    // Detect the trailing "/" from `ls -p` before capping length so a
    // 255-char directory name (256 with "/") isn't stripped into a file.
    var isDir = name.slice(-1) === "/"
    if (isDir) name = name.slice(0, -1)
    if (name === "") continue
    if (name.length > MAX_NAME_LENGTH) name = name.substring(0, MAX_NAME_LENGTH - 1) + "…"
    if (isDir) dirs.push({ name: name, isDir: true })
    else files.push({ name: name, isDir: false })
  }
  var byName = function(a, b) {
    return a.name.toLowerCase() < b.name.toLowerCase() ? -1 : (a.name.toLowerCase() > b.name.toLowerCase() ? 1 : 0)
  }
  dirs.sort(byName)
  files.sort(byName)
  return dirs.concat(files)
}

function joinRelative(base, name) {
  var prefix = String(base || "")
  if (prefix !== "" && prefix.slice(-1) !== "/") prefix += "/"
  return prefix + String(name || "")
}

function parentPath(path) {
  var text = String(path || "")
  if (text === "") return ""
  var idx = text.replace(/\/+$/, "").lastIndexOf("/")
  return idx < 0 ? "" : text.substr(0, idx)
}

function displayPath(path) {
  var text = String(path || "")
  return text === "" ? "/" : "/" + text
}

var GLYPHS = [
  { exts: ["jpg", "jpeg", "png", "gif", "webp", "avif", "heic", "svg", "bmp", "tif", "tiff"], glyph: "\uF03E" },
  { exts: ["mp4", "mov", "mkv", "webm", "avi", "m4v", "mpg", "mpeg", "wmv"], glyph: "\uF038" },
  { exts: ["mp3", "flac", "ogg", "wav", "m4a", "aac", "opus", "wma"], glyph: "\uF001" },
  { exts: ["zip", "tar", "gz", "xz", "zst", "bz2", "7z", "rar"], glyph: "\uF1C6" },
  { exts: ["pdf"], glyph: "\uF1C1" },
  { exts: ["doc", "docx", "odt", "rtf", "pages"], glyph: "\uF1C2" },
  { exts: ["xls", "xlsx", "ods", "csv", "numbers"], glyph: "\uF1C3" },
  { exts: ["ppt", "pptx", "odp", "key"], glyph: "\uF1C4" },
  { exts: ["txt", "md", "log", "conf", "ini", "toml", "yaml", "yml"], glyph: "\uF15C" },
  { exts: ["iso", "img"], glyph: "\uF8C8" },
  { exts: ["js", "py", "sh", "qml", "json", "c", "h", "cpp", "rs", "go", "ts"], glyph: "\uE796" }
]

function fileGlyph(name) {
  var base = String(name || "").toLowerCase()
  var dot = base.lastIndexOf(".")
  if (dot < 0) return "\uF016"
  var ext = base.substr(dot + 1)
  for (var i = 0; i < GLYPHS.length; i++) {
    if (GLYPHS[i].exts.indexOf(ext) >= 0) return GLYPHS[i].glyph
  }
  return "\uF016"
}

// ------------------------------------------------------------------ errors

function elideError(text, max) {
  var value = String(text || "").replace(/\s+/g, " ").trim()
  var limit = max || 160
  return value.length > limit ? value.substring(0, limit - 1) + "…" : value
}

// Node-only test harness hook; QML's JS engine has no `module`.
if (typeof module !== "undefined" && typeof module.exports !== "undefined") {
  module.exports = {
    normalizeShare: normalizeShare,
    splitFormShare: splitFormShare,
    splitV1Share: splitV1Share,
    parseSharesFile: parseSharesFile,
    slug: slug,
    shareSubtitle: shareSubtitle,
    findConflictingShare: findConflictingShare,
    saveShareList: saveShareList,
    buildSmbUri: buildSmbUri,
    parseGvfsEntry: parseGvfsEntry,
    parseGvfsListing: parseGvfsListing,
    entryMatches: entryMatches,
    mountedEntryFor: mountedEntryFor,
    isMounted: isMounted,
    parseListing: parseListing,
    joinRelative: joinRelative,
    parentPath: parentPath,
    displayPath: displayPath,
    fileGlyph: fileGlyph,
    elideError: elideError
  }
}
