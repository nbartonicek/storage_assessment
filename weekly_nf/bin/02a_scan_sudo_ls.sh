#!/bin/bash
# Frozen copy for weekly_nf (from scripts/full_scan_v1/02a_scan_sudo_ls.sh); only how it finds the storage
# folder (STORAGE, set by Nextflow) and the scripts beside it (BIN) differ from the original.
# Scan a target you can't read yourself (e.g. /scratch, /trigos_team) with sudo ls, which your sudo
# rule allows. Same results and layout as 01_scan_jobs.sh, so `01_scan_jobs.sh status` and
# 04_analyse.sbatch treat it like any other target: ../data/scans/<run>/<target>/...
#
# Usage, from the full_scan_v1 folder, as YOURSELF (never with sudo in front), in sinteractive,
# inside tmux or screen because one pass over a whole target can take hours:
#   bash 02a_scan_sudo_ls.sh --test FOLDER    compare with find on a folder you CAN read;
#                                                     writes only to ../data/tests/
#   [RUN=YYMMDD] bash 02a_scan_sudo_ls.sh TARGET
# TARGET is a label from ../data/lists/scan_targets.tsv (or TARGETS_FILE=... for test targets).
# RUN defaults to today; a test run can be named e.g. RUN=261118_test to keep it apart.
#
# What runs as root, and nothing else (both in your sudo rule, both read-only):
#   sudo /usr/bin/stat -c %F ROOT             is ROOT a real folder (not a link)?
#   sudo /usr/bin/ls -oRUAis -b ... ROOT       list every folder below ROOT with file details
# ls only reads folder listings and file details (lstat). It has no option that runs anything,
# deletes or writes, it opens no file (nothing is recalled) and it does not follow links.
# Snapshot folders are left out with --ignore. Its output goes into a pipe YOUR shell opens, so
# root writes nothing and every file here belongs to you. Nothing under ROOT is moved or changed.

set -uo pipefail
umask 077
shopt -s nullglob dotglob

# Never as root: then only ls and stat run with privileges
if [[ $EUID -eq 0 ]]; then echo "ERROR: run this as yourself, not with sudo; it calls sudo for ls and stat only" >&2; exit 1; fi
USAGE="Usage: bash 02a_scan_sudo_ls.sh --test FOLDER   |   [RUN=YYMMDD] bash 02a_scan_sudo_ls.sh TARGET"
BIN="$(cd "$(dirname "$0")" && pwd)"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
CONVERT="$BIN/02b_ls_to_tsv.awk"
FMT='%s\t%b\t%T@\t%i\t%n\t%u\t%p\n'

# The two root commands, in one place. ls: -o long without group, -R recursive, -U unsorted (less
# memory), -A hidden files too, -i inode, -s allocated size, -b escape odd characters in names.
# LC_ALL=C (kept by sudo) makes names come out as plain bytes and error messages use '...'.
root_type() { sudo -n /usr/bin/stat -c %F -- "$1" 2> /dev/null; }
root_ls() {
  LC_ALL=C sudo -n /usr/bin/ls -oRUAis -b --time-style=+%s --block-size=1 \
    --ignore=.snapshot --ignore=.snapshots --ignore='~snapshot' --ignore=.zfs -- "$1"
}

# Check a folder as root: must be a real folder. Asks for the sudo password if needed.
check_root() {
  sudo -v || { echo "ERROR: sudo refused" >&2; return 1; }
  local T; T="$(root_type "$1")"
  if [[ "$T" == "symbolic link" ]]; then echo "ERROR: $1 is a link; give the real folder" >&2; return 1; fi
  if [[ "$T" != directory ]]; then echo "ERROR: $1 not found, or sudo may not run stat (see sudo -l): '$T'" >&2; return 1; fi
}

# ---- test: sudo ls against find, on a folder you can read yourself -------------------------
if [[ "${1:-}" == --test ]]; then
  if [[ $# -ne 2 || "$2" != /* ]]; then echo "$USAGE   (give the full path)" >&2; exit 1; fi
  F="${2%/}"
  if [[ ! -r "$F" || ! -x "$F" ]]; then echo "ERROR: you can't read $F yourself; the test needs a folder find can read without sudo" >&2; exit 1; fi
  check_root "$F" || exit 1
  T="$STORAGE/data/tests/02a_$(date +%Y%m%d_%H%M%S)"; mkdir -p "$T" || exit 1
  echo "Test of $F, results in $T"

  # The same folder three ways: find as you (the reference), sudo ls converted, and the folder lists
  find "$F" \( -name .snapshot -o -name .snapshots -o -name '~snapshot' -o -name .zfs \) -prune -o -type f -printf "$FMT" 2> "$T/find_errors.log" \
    | LC_ALL=C awk -F'\t' -v OFS='\t' '{ $3 = int($3); print }' | LC_ALL=C sort > "$T/find.tsv"
  : > "$T/ls_entries.list0"
  root_ls "$F" 2> "$T/ls_errors.log" | LC_ALL=C awk -v ROOT="$F" -v DEPTH=2 -v ENTRIES="$T/ls_entries.list0" -f "$CONVERT" 2> "$T/convert_errors.log" \
    | LC_ALL=C sort > "$T/ls.tsv"
  find "$F" -mindepth 1 -maxdepth 2 \( -name .snapshot -o -name .snapshots -o -name '~snapshot' -o -name .zfs \) -prune -o \( -type d -o -type l \) -printf '%y\t%P\n' \
    | LC_ALL=C sort > "$T/find_entries.tsv"
  tr '\0' '\n' < "$T/ls_entries.list0" 2> /dev/null | LC_ALL=C sort > "$T/ls_entries.tsv"

  # Compare: files (all 7 columns), folder lists, and anything the converter could not read
  diff "$T/find.tsv" "$T/ls.tsv" > "$T/files.diff"; DF=$?
  diff "$T/find_entries.tsv" "$T/ls_entries.tsv" > "$T/entries.diff"; DE=$?
  NB=$(wc -l < "$T/convert_errors.log" | tr -d ' ')
  echo "  files with find:            $(wc -l < "$T/find.tsv" | tr -d ' ')"
  echo "  files with sudo ls:         $(wc -l < "$T/ls.tsv" | tr -d ' ')"
  echo "  lines that differ:          $(grep -c '^[<>]' "$T/files.diff")   (see files.diff; < find, > ls)"
  echo "  folder lists differ:        $([[ $DE -eq 0 ]] && echo no || echo "yes, see entries.diff")"
  echo "  ls lines not understood:    $NB   (see convert_errors.log)"
  echo "  error lines find / ls:      $(wc -l < "$T/find_errors.log" | tr -d ' ') / $(wc -l < "$T/ls_errors.log" | tr -d ' ')"
  if [[ $DF -eq 0 && $DE -eq 0 && $NB -eq 0 ]]; then echo "PASS: sudo ls gives exactly the same scan as find"; exit 0; fi
  echo "FAIL: send me the first lines of the .diff files and convert_errors.log"; exit 1
fi

# ---- scan a target ---------------------------------------------------------------------------
if [[ $# -ne 1 || "$1" == -* ]]; then echo "$USAGE" >&2; exit 1; fi
L="$1"
TARGETS_FILE="${TARGETS_FILE:-$STORAGE/data/lists/scan_targets.tsv}"
RUN="${RUN:-$(date +%y%m%d)}"
if [[ ! "$RUN" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "ERROR: RUN must be YYMMDD or YYMMDD_name, got: $RUN" >&2; exit 1; fi

# The target's folder and depth, from the targets list
ROOT=""; DEPTH=""
# X is the exclude column of the targets list, used by 01_scan_jobs.sh only
while IFS=$'\t' read -r A F D X; do [[ "$A" == "$L" ]] && { ROOT="${F%/}"; DEPTH="$D"; }; done < "$TARGETS_FILE"
if [[ -z "$ROOT" || "$ROOT" != /* || ! "$DEPTH" =~ ^[12]$ ]]; then echo "ERROR: $L is not in $TARGETS_FILE (or its line is wrong)" >&2; exit 1; fi
TDIR="$STORAGE/data/scans/$RUN/$L"

# A target already set up in this run (by this script or 01_scan_jobs.sh) is left alone
if [[ -e "$TDIR" ]]; then echo "ERROR: $TDIR already exists for this run; move it away first or use another RUN" >&2; exit 1; fi
check_root "$ROOT" || exit 1

# Work in a folder of our own, moved into place only when everything has finished. A run that
# stopped part way left this folder behind; it holds only this script's output.
WORK="$STORAGE/data/scans/$RUN/.${L}_sudo_work"
case "$WORK" in "$STORAGE"/data/scans/*) rm -rf "$WORK" ;; *) echo "ERROR: unexpected work folder $WORK" >&2; exit 1 ;; esac
mkdir -p "$WORK/groups" || exit 1
STAMP="$(date +%Y-%m-%d)"; STARTED="$(date '+%Y-%m-%d %H:%M')"
plain() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

# 1. One pass over the whole target as root, converted and compressed by you as it streams.
# The converter also writes the folders and links down to DEPTH, for the job lists, and the links ls
# could not read (unreadable_links.txt; recorded as not scanned in step 2, never a failure).
echo "$(date '+%H:%M') scanning $ROOT with sudo ls (this is the long part)"
: > "$WORK/entries.list0"; : > "$WORK/unreadable_links.txt"
root_ls "$ROOT" 2> "$WORK/errors.log" \
  | LC_ALL=C awk -v ROOT="$ROOT" -v DEPTH="$DEPTH" -v ENTRIES="$WORK/entries.list0" -v UNREADABLE="$WORK/unreadable_links.txt" -f "$CONVERT" 2> "$WORK/convert_errors.log" \
  | gzip > "$WORK/full_scan.tsv.gz"
RC=("${PIPESTATUS[@]}")
if grep -q '^sudo:' "$WORK/errors.log"; then echo "ERROR: sudo did not run ls (see $WORK/errors.log); nothing moved into place" >&2; exit 1; fi
if [[ ${RC[1]} -ne 0 ]]; then echo "ERROR: some ls lines could not be read (see $WORK/convert_errors.log); nothing moved into place" >&2; exit 1; fi
if [[ ${RC[2]} -ne 0 ]]; then echo "ERROR: compressing the scan failed; nothing moved into place. Work folder: $WORK" >&2; exit 1; fi
echo "$(date '+%H:%M') ls finished (exit ${RC[0]}: 0 fine, 1 or 2 usually means some folders could not be read, see errors.log)"

# 2. Sort the entries the same way 01_scan_jobs.sh does: plain-named folders are groups (depth 2)
# or units; links and odd names are written down. Files directly in a folder go to _other.
printf 'path\treason\n' > "$WORK/not_scanned.tsv"
# Links ls could not read (step 1): not followed, as every link
while IFS= read -r P; do printf '%s\tunreadable entry (a link ls could not read), not followed\n' "$P" >> "$WORK/not_scanned.tsv"; done < "$WORK/unreadable_links.txt"
[[ -s "$WORK/unreadable_links.txt" ]] && echo "$(date '+%H:%M') $(wc -l < "$WORK/unreadable_links.txt" | tr -d ' ') link(s) ls could not read, recorded as not scanned"
: > "$WORK/groups.list"; : > "$WORK/units.tsv"
[[ "$DEPTH" == 1 ]] && echo . > "$WORK/groups.list"
while IFS=$'\t' read -r -d '' Y P; do
  IFS=/ read -r -a PART <<< "$P"; N="${PART[-1]}"
  if [[ "$Y" == l ]]; then printf '%s/%s\tlink, not followed\n' "$ROOT" "$P" >> "$WORK/not_scanned.tsv"; continue; fi
  [[ "$Y" == d ]] || continue
  if ! plain "$N"; then printf '%s/%s\tname not plain: scanned with _other\n' "$ROOT" "$P" >> "$WORK/not_scanned.tsv"; continue; fi
  if [[ "$DEPTH" == 1 ]]; then printf '.\t%s\n' "$N" >> "$WORK/units.tsv"
  elif [[ ${#PART[@]} -eq 1 ]]; then echo "$N" >> "$WORK/groups.list"
  else printf '%s\t%s\n' "${PART[0]}" "$N" >> "$WORK/units.tsv"; fi
done < "$WORK/entries.list0"
LC_ALL=C sort -u -o "$WORK/groups.list" "$WORK/groups.list"
# A unit inside an odd-named group belongs to _other; keep only units of listed groups
LC_ALL=C awk -F'\t' 'FILENAME == ARGV[1] { g[$1] = 1; next } ($1 in g)' "$WORK/groups.list" "$WORK/units.tsv" | LC_ALL=C sort -u > "$WORK/units.ok"
mv "$WORK/units.ok" "$WORK/units.tsv"
while IFS= read -r G; do LC_ALL=C awk -F'\t' -v g="$G" '$1 == g { print $2 }' "$WORK/units.tsv" > "$WORK/groups/$G.list"; done < "$WORK/groups.list"
: > "$WORK/other.list0"
echo "$(date '+%H:%M') $(wc -l < "$WORK/units.tsv" | tr -d ' ') folder(s) in $(wc -l < "$WORK/groups.list" | tr -d ' ') group(s)"

# 3. Split into the usual layout. ls -R lists one folder completely before the next, so each
# unit's lines arrive together; a file is closed when the next unit starts and reopened if needed.
# Files directly in ROOT or a group, and anything under odd names, go to _other.
# Error lines are split the same way, by the path inside the quotes.
echo "$(date '+%H:%M') splitting into folders"
HDR=$'size_bytes\talloc_blocks\tmtime_epoch\tinode\tnlinks\towner\tpath'
mkdir -p "$WORK/_other"
SPLIT='
  BEGIN { FS = "\t" }
  FILENAME == ARGV[1] { u[$1 "/" $2] = 1; next }
  {
    if (MODE == "err") { p = $0; sub(/^[^'"'"']*'"'"'/, "", p); sub(/'"'"'[^'"'"']*$/, "", p) }
    else { p = $7; for (i = 8; i <= NF; i++) p = p "\t" $i }
    rel = substr(p, length(ROOT) + 2); n = split(rel, a, "/")
    if (DEPTH == 1) { k = "." "/" a[1]; d = (n >= 2 && (k in u)) ? W "/people/" a[1] : W "/_other" }
    else            { k = a[1] "/" a[2]; d = (n >= 3 && (k in u)) ? W "/by_group/" a[1] "/people/" a[2] : W "/_other" }
    f = d "/" OUTNAME
    if (f != cur) { if (cur != "" && cur != oth) close(cur); cur = f }
    if (!(d in made)) { made[d] = 1; system("mkdir -p \"" d "\"") }
    print >> f
  }'
gzip -dc "$WORK/full_scan.tsv.gz" | LC_ALL=C awk -v ROOT="$ROOT" -v DEPTH="$DEPTH" -v W="$WORK" -v MODE=scan -v OUTNAME="scan_${STAMP}.tsv" -v oth="$WORK/_other/scan_${STAMP}.tsv" "$SPLIT" "$WORK/units.tsv" - \
  || { echo "ERROR: splitting failed; nothing moved into place. Work folder: $WORK" >&2; exit 1; }
LC_ALL=C awk -v ROOT="$ROOT" -v DEPTH="$DEPTH" -v W="$WORK" -v MODE=err -v OUTNAME="scan_${STAMP}.errors.log" -v oth="$WORK/_other/scan_${STAMP}.errors.log" "$SPLIT" "$WORK/units.tsv" "$WORK/errors.log"

# Every unit and _other gets a scan (header, even if empty), an errors file and a status line,
# the same as the per-folder jobs write
status_for() {  # folder name
  local D="$1" NAME="$2" S="$1/scan_${STAMP}.tsv" E="$1/scan_${STAMP}.errors.log" FILES PROB STATE
  mkdir -p "$D"; touch "$S" "$E"
  { printf '%s\n' "$HDR"; cat "$S"; } > "$S.tmp" && mv -f "$S.tmp" "$S" && gzip -f "$S"
  FILES=$(( $(gzip -dc "$S.gz" | wc -l) - 1 )); PROB=$(wc -l < "$E" | tr -d ' ')
  if [[ $PROB -gt 0 ]]; then STATE=done_with_problems; elif [[ $FILES -eq 0 ]]; then STATE=empty; else STATE=done; fi
  printf 'name\tstate\tfiles\tproblems\tscan\tjob\tstarted\tfinished\tnote\n%s\t%s\t%s\t%s\t%s\tsudo\t%s\t%s\tscanned with 02a (sudo ls)\n' \
    "$NAME" "$STATE" "$FILES" "$PROB" "scan_${STAMP}.tsv.gz" "$STARTED" "$(date '+%Y-%m-%d %H:%M')" > "$D/status.tsv"
}
while IFS=$'\t' read -r G U; do
  if [[ "$G" == . ]]; then status_for "$WORK/people/$U" "$U"; else status_for "$WORK/by_group/$G/people/$U" "$U"; fi
done < "$WORK/units.tsv"
status_for "$WORK/_other" _other

# Totals must match: every line of the full pass is in exactly one folder
N_FULL=$(gzip -dc "$WORK/full_scan.tsv.gz" | wc -l | tr -d ' ')
N_SPLIT=0; for f in $(find "$WORK" -name "scan_${STAMP}.tsv.gz"); do N_SPLIT=$(( N_SPLIT + $(gzip -dc "$f" | wc -l) - 1 )); done
if [[ "$N_FULL" -ne "$N_SPLIT" ]]; then echo "ERROR: $N_FULL lines found but $N_SPLIT after splitting; nothing moved into place. Work folder: $WORK" >&2; exit 1; fi

# Into place. The full pass is kept beside it (not named scan_*, so it is not counted twice).
printf '%s\t%s\n' "$ROOT" "$DEPTH" > "$WORK/target.txt"
mv "$WORK" "$TDIR" || { echo "ERROR: could not move $WORK to $TDIR" >&2; exit 1; }
echo "$(date '+%H:%M') done: $N_FULL files in $TDIR"
echo "Errors (if any): $TDIR/errors.log"
echo "Check with: RUN=$RUN bash 01_scan_jobs.sh status $L"
