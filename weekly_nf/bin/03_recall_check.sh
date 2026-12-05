#!/bin/bash
# Frozen copy for weekly_nf (from scripts/full_scan_v1/03_recall_check.sbatch); only how it finds the storage
# folder (STORAGE, set by Nextflow) and the scripts beside it (BIN) differ from the original.
#SBATCH --partition=rhel_short
#SBATCH --time=0-08:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=4G
#SBATCH --mail-type=FAIL

# Checks that a whole dated run caused no recalls: for every scan in the run, 03a_check_recall_one.sh
# re-stats a random sample of the files that were stubs at scan time and reports any whose space
# on disk has grown back. stat only: nothing is opened. Submit some hours after the scans finish.
# Submitted by: RUN=YYMMDD bash 01_scan_jobs.sh recall
#   N_SAMPLE  stubs re-checked per scan (default 200, 0 = all), set in the environment
# Output: <run>/recall_check/summary.tsv (one line per scan) and per-scan reports beside it.

set -uo pipefail
umask 077
if [[ $# -ne 1 || ! -d "$1" ]]; then echo "Usage: sbatch 03_recall_check.sbatch RUN_DIR" >&2; exit 1; fi
RUN_DIR="${1%/}"
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
[[ -f "$SCRIPTS/03a_check_recall_one.sh" ]] || { echo "ERROR: 03a_check_recall_one.sh not found beside this script" >&2; exit 1; }
N_SAMPLE="${N_SAMPLE:-200}"
OUT="$RUN_DIR/recall_check"
mkdir -p "$OUT/files"

# One line per scan: where it is, the exit code (0 none, 2 recalls, 3 inconclusive) and the counts
printf 'scan\texit\tstubs_at_scan\trechecked\trecalled\tmodified\tmissing\n' > "$OUT/summary.tsv.tmp"
find "$RUN_DIR" -name 'scan_*.tsv.gz' -not -path "$OUT/*" -not -path '*_sudo_work/*' -print0 | sort -z | while IFS= read -r -d '' SCAN; do
  REL="${SCAN#$RUN_DIR/}"
  DEST="$OUT/files/$(dirname "$REL" | tr '/' '+')"
  mkdir -p "$DEST"
  LOG="$DEST/check.txt"
  bash "$SCRIPTS/03a_check_recall_one.sh" "$SCAN" "$N_SAMPLE" "$DEST" > "$LOG" 2>&1
  RC=$?
  get() { sed -n "s/^ *$1: *\([0-9]*\).*/\1/p" "$LOG" | head -1; }
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$REL" "$RC" "$(get 'stubbed at scan time')" "$(get 're-checked')" \
    "$(get 'RECALLED')" "$(get 'modified since scan')" "$(get 'missing\/unreadable')" >> "$OUT/summary.tsv.tmp"
done
mv -f "$OUT/summary.tsv.tmp" "$OUT/summary.tsv"

# Headline: any scan with recalls, or with an inconclusive check, is listed
echo "Recall check of $RUN_DIR ($(date)), $N_SAMPLE stubs per scan"
LC_ALL=C awk -F'\t' 'NR > 1 { n++; s += $3; c += $4; r += $5; if ($2 == 2) bad = bad "\n  RECALLS: " $1; if ($2 == 3) inc = inc "\n  inconclusive: " $1 }
            END { printf "  scans: %d, stubs at scan time: %d, re-checked: %d, recalled: %d%s%s\n", n, s, c, r, bad, inc }' "$OUT/summary.tsv"
