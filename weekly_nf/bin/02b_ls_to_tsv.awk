# Turn the output of
#   LC_ALL=C ls -oRUAis -b --time-style=+%s --block-size=1 --ignore=<snapshots> ROOT
# into the same columns as find -printf in 01b_find_scan.sh:
#   size_bytes  alloc_blocks(512 B)  mtime_epoch  inode  nlinks  owner  path
# one line per regular file (no header), on stdout. Run with LC_ALL=C so bytes stay bytes.
# Variables: ROOT (the folder given to ls), DEPTH (1 or 2), ENTRIES (file for the folder list:
# "type<TAB>path below ROOT" NUL-separated, for folders and links down to DEPTH).
# Lines it cannot read are counted and shown on stderr; a non-zero count stops 02a.
#
# What ls prints, per folder: a header line "<path>:", a line "total N", then one line per entry
#   <inode> <allocated bytes> <mode> <links> <owner> <size> <mtime epoch> <name>
# and a blank line before the next header. -b writes odd characters in names as backslash escapes
# (\n, \t, \\, \ooo, possibly "\ " for a space), which are turned back into the real bytes here.

# Turn ls -b escapes back into bytes; most names have none, so they are returned at once
function dec(s,    out, i, n, c, v, k) {
  if (index(s, "\\") == 0) return s
  out = ""; n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c != "\\" || i == n) { out = out c; continue }
    c = substr(s, ++i, 1)
    if (c ~ /[0-7]/) {
      v = 0
      for (k = 0; k < 3 && substr(s, i, 1) ~ /[0-7]/; k++) { v = v * 8 + substr(s, i, 1); i++ }
      i--; out = out sprintf("%c", v)
    }
    else if (c == "n") out = out "\n"
    else if (c == "t") out = out "\t"
    else if (c == "r") out = out "\r"
    else if (c == "a") out = out "\a"
    else if (c == "b") out = out "\b"
    else if (c == "f") out = out "\f"
    else if (c == "v") out = out "\v"
    else out = out c          # \\ \  \' \" \? and anything else: the character itself
  }
  return out
}

BEGIN { OFS = "\t"; header_next = 1; rl = length(ROOT) }

# A blank line separates folders; the next line is a folder header
$0 == "" { header_next = 1; next }

# Folder header: "<escaped path>:"
header_next && /:$/ { dir = dec(substr($0, 1, length($0) - 1)); header_next = 0; next }

# Device files show "major, minor" instead of a size; find -type f leaves them out too
/^ *[0-9]+ +[0-9]+ +[bc]/ { next }

# Folder size line
/^total [0-9]+$/ { next }

# An entry line. Fields up to the time are split on spaces; the rest of the line is the name.
{
  if (!match($0, /^ *[0-9]+ +[0-9]+ +[-a-zA-Z?][^ ]* +[0-9]+ +[^ ]+ +[0-9]+ +-?[0-9]+ /)) {
    bad++; print "02b: could not read ls line under '" dir "': " $0 > "/dev/stderr"; next
  }
  split(substr($0, 1, RLENGTH), f, / +/)
  if (f[1] == "") { for (k = 1; k < 8; k++) f[k] = f[k + 1] }   # leading spaces give an empty first field
  ino = f[1]; alloc = f[2]; mode = f[3]; nl = f[4]; ow = f[5]; sz = f[6]; mt = f[7]
  name = substr($0, RLENGTH + 1)
  type = substr(mode, 1, 1)

  # Links: the name is before " -> target"
  if (type == "l") { p = index(name, " -> "); if (p > 0) name = substr(name, 1, p - 1) }
  path = dir "/" dec(name)

  # Folders and links down to DEPTH, for the job lists (relative to ROOT)
  if (type == "d" || type == "l") {
    rel = substr(path, rl + 2); depth = split(rel, parts, "/")
    if (depth <= DEPTH) printf "%s\t%s%c", type, rel, 0 > ENTRIES
    next
  }

  # Regular files only, like find -type f. Allocated bytes back to 512-byte blocks.
  if (type == "-") print sz, int(alloc / 512), mt, ino, nl, ow, path
}

END { if (bad > 0) { print bad " ls line(s) could not be read" > "/dev/stderr"; exit 3 } }
