#!/usr/bin/env bash
# Checks whether a scan caused archived files to be recalled.
# Takes files that were stubs at scan time, stats them again and reports any
# whose allocated size has grown back. stat doesn't open files.
#
# Usage: bash 03a_check_recall_one.sh SCAN_FILE [N_SAMPLE] [OUT_DIR]
#   SCAN_FILE  output of 01b_find_scan.sh (.tsv.gz or .tsv.partial)
#   N_SAMPLE   number of stubs to re-check, 0 = all (default 1000)
#   OUT_DIR    default: same folder as SCAN_FILE
# Output: OUT_DIR/recall_check_<YYYY-MM-DD_HHMM>.tsv and a summary on stdout
# Exit: 0 no recalls, 1 usage error, 2 recalls found, 3 inconclusive
#
# Run some hours after the scan, since recalls are asynchronous. A few recalls can
# be normal user activity; a large fraction would point at the scan.
# Run in sinteractive or sbatch, not on the login node.

set -uo pipefail

# Arguments
if [[ $# -lt 1 ]]; then
  echo "Usage: bash $0 SCAN_FILE [N_SAMPLE] [OUT_DIR]" >&2
  exit 1
fi
SCAN="$1"
N_SAMPLE="${2:-1000}"
OUT_DIR="${3:-$(dirname "$SCAN")}"
STAMP="$(date +%Y-%m-%d_%H%M)"
OUT="$OUT_DIR/recall_check_${STAMP}.tsv"

# A stub is >= 64 KiB with < 10% of it allocated on disk (same as storage_data.R)
STUB_MIN_BYTES=65536
STUB_ALLOC_FRAC=0.10

# Check inputs
if [[ ! -f "$SCAN" ]]; then
  echo "ERROR: scan file $SCAN not found" >&2
  exit 1
fi
if ! [[ "$N_SAMPLE" =~ ^[0-9]+$ ]]; then
  echo "ERROR: N_SAMPLE must be a whole number (0 = all), got '$N_SAMPLE'" >&2
  exit 1
fi
mkdir -p "$OUT_DIR"

# Temp folder, removed on exit
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Keep only files that were stubs at scan time
if [[ "$SCAN" == *.gz ]]; then reader=(gzip -dc "$SCAN"); else reader=(cat "$SCAN"); fi
"${reader[@]}" | LC_ALL=C awk -F'\t' -v min="$STUB_MIN_BYTES" -v frac="$STUB_ALLOC_FRAC" \
  'NR > 1 && $1 >= min && $2 * 512 < frac * $1' > "$TMP/stubs_all.tsv"
n_stubs=$(wc -l < "$TMP/stubs_all.tsv")
if [[ $n_stubs -eq 0 ]]; then
  echo "No stubbed files in $SCAN - nothing to check."
  exit 0
fi

# Random sample of stubs
if [[ $N_SAMPLE -gt 0 && $n_stubs -gt $N_SAMPLE ]]; then
  shuf -n "$N_SAMPLE" "$TMP/stubs_all.tsv" > "$TMP/stubs.tsv"
else
  cp "$TMP/stubs_all.tsv" "$TMP/stubs.tsv"
fi
n_check=$(wc -l < "$TMP/stubs.tsv")

# With RECALL_SUDO=1 (01_scan_jobs.sh recall --sudo) files in folders locked to you are checked with
# sudo stat, which your sudo rule allows; stat only reads file details, it opens nothing.
STAT=(stat); [[ "${RECALL_SUDO:-0}" == 1 ]] && STAT=(sudo -n /usr/bin/stat)
# stat the sampled files again (path is the last column of the scan).
# %s size, %b blocks, %B block size, %Y mtime, %n path. --printf so \t works.
LC_ALL=C awk -F'\t' '{ print $NF }' "$TMP/stubs.tsv" | tr '\n' '\0' \
  | xargs -0 -r "${STAT[@]}" --printf '%s\t%b\t%B\t%Y\t%n\n' > "$TMP/now.tsv" 2> "$TMP/stat_err"

# Sanity check on the stat output
if [[ -s "$TMP/now.tsv" ]] && ! LC_ALL=C awk -F'\t' 'NF != 5 { exit 1 }' "$TMP/now.tsv"; then
  echo "ERROR: unexpected stat output (not 5 tab-separated columns), first line:" >&2
  head -1 "$TMP/now.tsv" >&2
  exit 3
fi

# Compare scan vs now:
#   missing   gone or unreadable
#   modified  size or mtime changed, so skipped
#   recalled  allocation now >= 10% of size
#   stubbed   still archived
# Files are matched by name rather than FNR == NR, which fails if now.tsv is empty.
LC_ALL=C awk -F'\t' -v OFS='\t' -v frac="$STUB_ALLOC_FRAC" '
  FILENAME == ARGV[1] { size[$5] = $1; alloc[$5] = $2 * $3; mt[$5] = $4; next }
  {
    p = $NF
    if (!(p in size))                                   status = "missing"
    else if (size[p] != $1 || int(mt[p]) != int($3))    status = "modified"
    else if (alloc[p] >= frac * $1)                     status = "recalled"
    else                                                status = "stubbed"
    print status, $1, $2 * 512, (p in alloc ? alloc[p] : "NA"), p
  }' "$TMP/now.tsv" "$TMP/stubs.tsv" > "$TMP/classified.tsv"

# Per-file report, recalled first
{
  printf 'status\tsize_bytes\talloc_bytes_at_scan\talloc_bytes_now\tpath\n'
  for s in recalled modified missing stubbed; do
    LC_ALL=C awk -F'\t' -v s="$s" '$1 == s' "$TMP/classified.tsv"
  done
} > "$OUT"

# Summary
count() { LC_ALL=C awk -F'\t' -v s="$1" '$1 == s' "$TMP/classified.tsv" | wc -l; }
n_recalled=$(count recalled)
echo "Recall check of $SCAN  ($(date))"
echo "  stubbed at scan time:  $n_stubs"
echo "  re-checked:            $n_check"
echo "  still stubbed:         $(count stubbed)"
echo "  RECALLED:              $n_recalled"
echo "  modified since scan:   $(count modified)"
echo "  missing/unreadable:    $(count missing)"
echo "  per-file report:       $OUT"

# First few stat errors, if any
n_err=$(wc -l < "$TMP/stat_err")
if [[ $n_err -gt 0 ]]; then
  echo "  stat errors:           $n_err (first 5 below)"
  head -5 "$TMP/stat_err" | sed 's/^/    /'
fi

# Exit 2 if anything was recalled
if [[ $n_recalled -gt 0 ]]; then
  echo "WARNING: $n_recalled file(s) recalled since the scan - see $OUT" >&2
  exit 2
fi

# Exit 3 if more than half the files couldn't be checked (wrong node, mount or permissions)
n_missing=$(count missing)
if [[ $((2 * n_missing)) -gt $n_check ]]; then
  echo "ERROR: $n_missing of $n_check files could not be checked - result INCONCLUSIVE, not 'no recalls'." >&2
  echo "       Check the stat errors above, and that this node sees the scanned paths." >&2
  exit 3
fi
