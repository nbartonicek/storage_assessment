#!/usr/bin/env bash
# Frozen copy for weekly_nf (from scripts/full_scan_v1/01b_find_scan.sh); only how it finds the storage
# folder (STORAGE, set by Nextflow) and the scripts beside it (BIN) differ from the original.
# Lists every file under the given folders with its size, space used on disk,
# mtime, inode, link count and owner. Uses find -printf only (directory listing + lstat),
# so file contents are never opened and archived files are not recalled.
#
# Usage: bash 01b_find_scan.sh [-o OUT_DIR] [-s] INPUT_DIR [INPUT_DIR ...]
#        bash 01b_find_scan.sh --compare FOLDER
#   -o OUT_DIR  output folder (default: ../data)
#   -s          scan with sudo ls instead of find, for folders you can't read yourself. Only
#               /usr/bin/ls runs as root (allowed by your sudo rule, no password). It reads listings
#               and file details only, opens nothing and follows no links; 02b_ls_to_tsv.awk turns
#               its output into exactly the same columns as find. Its output goes into a pipe
#               opened by you, so root writes nothing.
#   --compare   scan FOLDER (one you CAN read) both ways into ../../data/tests/ and check the two
#               scans are identical. Run once before using -s for real.
# Output: OUT_DIR/scan_<YYYY-MM-DD>.tsv.gz and scan_<date>.errors.log
#
# Run in sinteractive or sbatch, not on the login node. Examples:
#   bash 01b_find_scan.sh /researchers/nenad.bartonicek
#   bash 01b_find_scan.sh -o ../data/sample /researchers/aaron.brunker /researchers/abby.moore
#   sbatch -p rhel_short -c 1 --mem=4G -t 0-08:00 \
#     --wrap "bash 01b_find_scan.sh -o ../data/all_folders /researchers"

set -uo pipefail

# Arguments: optional -o, then one or more input folders
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STORAGE_DIR="${STORAGE:?set STORAGE to the storage project folder}"
OUT_DIR="$STORAGE_DIR/data"
usage="Usage: bash $0 [-o OUT_DIR] [-s] INPUT_DIR [INPUT_DIR ...]   or   bash $0 --compare FOLDER"

# --compare: the same folder scanned with find and with sudo ls must give identical scans
# (mtime compared in whole seconds, since ls shows whole seconds). Writes only to data/tests.
if [[ "${1:-}" == --compare ]]; then
  if [[ $# -ne 2 || "$2" != /* || ! -r "$2" ]]; then echo "Usage: bash $0 --compare /full/path/to/a/folder/you/can/read" >&2; exit 1; fi
  T="$STORAGE_DIR/data/tests/01b_compare_$(date +%Y%m%d_%H%M%S)"
  bash "$0" -o "$T/find" "$2" > /dev/null || exit 1
  bash "$0" -o "$T/sudo_ls" -s "$2" > /dev/null || exit 1
  norm() { gzip -dc "$1" | LC_ALL=C awk -F'\t' -v OFS='\t' 'NR > 1 { $3 = int($3); print }' | LC_ALL=C sort; }
  norm "$T"/find/scan_*.tsv.gz > "$T/find.tsv"; norm "$T"/sudo_ls/scan_*.tsv.gz > "$T/sudo_ls.tsv"
  diff "$T/find.tsv" "$T/sudo_ls.tsv" > "$T/files.diff"; D=$?
  echo "find: $(wc -l < "$T/find.tsv") files, sudo ls: $(wc -l < "$T/sudo_ls.tsv") files, differing lines: $(grep -c '^[<>]' "$T/files.diff")"
  echo "errors: find $(cat "$T"/find/*.errors.log | wc -l), sudo ls $(cat "$T"/sudo_ls/*.errors.log | wc -l)   (results in $T)"
  if [[ $D -eq 0 ]]; then echo "PASS: identical"; exit 0; else echo "FAIL: see $T/files.diff"; exit 1; fi
fi

SUDO=0
while getopts ":o:s" opt; do
  case "$opt" in
    o) OUT_DIR="$OPTARG" ;;
    s) SUDO=1 ;;
    *) echo "$usage" >&2; exit 1 ;;
  esac
done
shift $((OPTIND - 1))
if [[ $# -lt 1 ]]; then
  echo "$usage" >&2
  exit 1
fi

# Stop if an input folder doesn't exist
ROOTS=()
for r in "$@"; do
  r="${r%/}"
  if [[ ! -d "$r" ]]; then
    echo "ERROR: $r does not exist or is not a directory (is the share mounted here?)" >&2
    exit 1
  fi
  ROOTS+=("$r")
done

# Stop if one input is inside another (files would be counted twice)
for a in "${ROOTS[@]}"; do
  for b in "${ROOTS[@]}"; do
    if [[ "$a" != "$b" && "$b/" == "$a/"* ]]; then
      echo "ERROR: $b is inside $a - give only one of them" >&2
      exit 1
    fi
  done
done

STAMP="$(date +%Y-%m-%d)"
OUT="$OUT_DIR/scan_${STAMP}.tsv"
ERR="$OUT_DIR/scan_${STAMP}.errors.log"

# Don't overwrite today's scan
if [[ -e "$OUT.gz" ]]; then
  echo "ERROR: $OUT.gz already exists - move it away first" >&2
  exit 1
fi
mkdir -p "$OUT_DIR"

echo "Scanning on $(hostname):"
printf '  %s\n' "${ROOTS[@]}"
echo "  output: $OUT.gz"
echo "  errors: $ERR"
echo "  started: $(date)"

# One line per regular file. Skips this project's own folder and snapshot folders.
# %s size, %b 512-byte blocks allocated (small for archived stubs), %T@ mtime,
# %i inode, %n link count, %u owner (a number if the account has no name), %p path (last column). Symlinks are not followed.
# Written to .partial first so an interrupted run is obvious.
# With -s, sudo ls lists each folder instead (same columns; snapshot folders skipped with --ignore).
# ls can't leave out one path, so -s refuses a folder that holds this project's own folder.
if [[ $SUDO -eq 1 ]]; then
  for r in "${ROOTS[@]}"; do
    if [[ "$STORAGE_DIR/" == "$r/"* ]]; then echo "ERROR: -s can't scan $r, which holds this project's folder" >&2; exit 1; fi
  done
fi
{
  printf 'size_bytes\talloc_blocks\tmtime_epoch\tinode\tnlinks\towner\tpath\n'
  if [[ $SUDO -eq 1 ]]; then
    for r in "${ROOTS[@]}"; do
      LC_ALL=C sudo -n /usr/bin/ls -oRUAis -b --time-style=+%s --block-size=1 \
        --ignore=.snapshot --ignore=.snapshots --ignore='~snapshot' --ignore=.zfs -- "$r" \
        | LC_ALL=C awk -v ROOT="$r" -v DEPTH=0 -v ENTRIES=/dev/null -f "$SCRIPT_DIR/02b_ls_to_tsv.awk"
    done 2>"$ERR"
  else
    find "${ROOTS[@]}" \( -path "$STORAGE_DIR" -o -name .snapshot -o -name .snapshots -o -name '~snapshot' -o -name .zfs \) -prune \
      -o -type f -printf '%s\t%b\t%T@\t%i\t%n\t%u\t%p\n' 2>"$ERR"
  fi
} > "$OUT.partial"
status=$?
# sudo refusing is a failure, not a scan problem: keep nothing
if [[ $SUDO -eq 1 ]] && grep -q '^sudo:' "$ERR"; then
  echo "ERROR: sudo did not run ls (see $ERR)" >&2; rm -f "$OUT.partial"; exit 1
fi

# Rename and compress once finished
mv "$OUT.partial" "$OUT"
n_files=$(($(wc -l < "$OUT") - 1))
gzip "$OUT"

# Report any errors (e.g. permission denied); the scan is kept either way
n_err=$(wc -l < "$ERR")
echo "  finished: $(date)"
echo "  files recorded: $n_files"
if [[ $status -ne 0 || $n_err -gt 0 ]]; then
  echo "WARNING: $n_err error line(s) (e.g. permission denied) - see $ERR" >&2
fi
