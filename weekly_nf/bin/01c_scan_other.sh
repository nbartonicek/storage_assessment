#!/bin/bash
# Frozen copy for weekly_nf (from scripts/full_scan_v1/01c_scan_other.sbatch); only how it finds the storage
# folder (STORAGE, set by Nextflow) and the scripts beside it (BIN) differ from the original.
#SBATCH --partition=rhel_short
#SBATCH --time=0-08:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=4G
#SBATCH --mail-type=FAIL

# The part of a target that the per-folder scan jobs don't cover, so nothing is left out silently:
#   1. files lying directly in the target folder or directly in one of its group folders
#   2. folders whose names are not plain (spaces, odd characters), each scanned whole
# Submitted by 01_scan_jobs.sh, which passes:
#   OUT_DIR      ../data/scans/<run>/<target>/_other
#   ROOT         the target folder
#   GROUPS_LIST  groups.list of the target ("." = the target itself)
#   OTHER_LIST0  NUL-separated list of the odd-named folders
#
# In sudo mode (SCAN_SUDO=1), odd-named folders are listed with sudo ls instead of find.
# Never recalls anything: find -printf only (directory listing + lstat), no file is opened,
# links are not followed. Same columns as 01b_find_scan.sh, so the same tools read it.

set -uo pipefail
umask 077

# Arguments
if [[ $# -ne 4 ]]; then echo "Usage: sbatch 01c_scan_other.sbatch OUT_DIR ROOT GROUPS_LIST OTHER_LIST0" >&2; exit 1; fi
OUT_DIR="$1"; ROOT="${2%/}"; GROUPS_LIST="$3"; OTHER="$4"
for f in "$GROUPS_LIST" "$OTHER"; do [[ -f "$f" ]] || { echo "ERROR: not found: $f" >&2; exit 1; }; done
[[ -d "$ROOT" && ! -L "$ROOT" ]] || { echo "ERROR: $ROOT is not a real folder" >&2; exit 1; }
mkdir -p "$OUT_DIR" || exit 1
STORAGE_DIR="${STORAGE:?set STORAGE to the storage project folder}"
BIN="$(cd "$(dirname "$0")" && pwd)"
STARTED="$(date '+%Y-%m-%d %H:%M')"

# One line of status, the same columns as the per-folder jobs
status() {  # state files problems scan note
  printf 'name\tstate\tfiles\tproblems\tscan\tjob\tstarted\tfinished\tnote\n_other\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$1" "$2" "$3" "$4" "${SLURM_JOB_ID:-}" "$STARTED" "$(date '+%Y-%m-%d %H:%M')" "$5" > "$OUT_DIR/status.tsv.tmp"
  mv -f "$OUT_DIR/status.tsv.tmp" "$OUT_DIR/status.tsv"
}

# A finished scan is kept
if compgen -G "$OUT_DIR/scan_*.tsv.gz" > /dev/null; then echo "already scanned, skipping"; exit 0; fi
STAMP="$(date +%Y-%m-%d)"
OUT="$OUT_DIR/scan_${STAMP}.tsv"; ERR="$OUT_DIR/scan_${STAMP}.errors.log"
rm -f "$OUT_DIR"/scan_*.tsv.partial
status running 0 0 "" ""
FMT='%s\t%b\t%T@\t%i\t%n\t%u\t%p\n'

{
  printf 'size_bytes\talloc_blocks\tmtime_epoch\tinode\tnlinks\towner\tpath\n'
  # 1. Files directly in the target and directly in each group folder (one level, no descent)
  while IFS= read -r G; do
    if [[ "$G" == . ]]; then D="$ROOT"; else D="$ROOT/$G"; fi
    find "$D" -mindepth 1 -maxdepth 1 -type f -printf "$FMT"
  done < "$GROUPS_LIST"
  # 2. Folders with odd names, whole, skipping snapshots and this project's own folder
  while IFS= read -r -d '' D; do
    [[ -d "$D" && ! -L "$D" ]] || { echo "skipped, not a real folder: $D" >&2; continue; }
    # In sudo mode (SCAN_SUDO=1) these folders may be locked to you, so sudo ls lists them, as in 01b -s
    if [[ "${SCAN_SUDO:-0}" == 1 && "$STORAGE_DIR/" != "$D/"* ]]; then
      LC_ALL=C sudo -n /usr/bin/ls -oRUAis -b --time-style=+%s --block-size=1 \
        --ignore=.snapshot --ignore=.snapshots --ignore='~snapshot' --ignore=.zfs -- "$D" \
        | LC_ALL=C awk -v ROOT="$D" -v DEPTH=0 -v ENTRIES=/dev/null -f "$BIN/02b_ls_to_tsv.awk"
    else
      find "$D" \( -path "$STORAGE_DIR" -o -name .snapshot -o -name .snapshots -o -name '~snapshot' -o -name .zfs \) -prune -o -type f -printf "$FMT"
    fi
  done < "$OTHER"
} > "$OUT.partial" 2> "$ERR"

# sudo refusing is a failure, not a scan problem: keep nothing
if [[ "${SCAN_SUDO:-0}" == 1 ]] && grep -q '^sudo:' "$ERR"; then
  rm -f "$OUT.partial"; status failed 0 0 "" "sudo did not run ls, see $(basename "$ERR")"; exit 1
fi

# Rename and compress once finished, then record what was found
mv "$OUT.partial" "$OUT" && gzip "$OUT" || { status failed 0 0 "" "could not write the scan"; exit 1; }
FILES=$(( $(gzip -dc "$OUT.gz" | wc -l) - 1 ))
PROBLEMS=$(wc -l < "$ERR" | tr -d ' ')
if [[ "$PROBLEMS" -gt 0 ]]; then STATE=done_with_problems; elif [[ "$FILES" -eq 0 ]]; then STATE=empty; else STATE=done; fi
status "$STATE" "$FILES" "$PROBLEMS" "$(basename "$OUT.gz")" ""
echo "_other: $STATE, $FILES files, $PROBLEMS problem line(s)"
