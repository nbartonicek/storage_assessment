#!/bin/bash
# The per-scan steps of the estimator and the removal packages, in batches for Nextflow. New for
# weekly_nf: the task lists of scripts/estimator_v2/02_cube.sbatch and scripts/remove_v1/
# 01_remove_packages.sbatch (same columns, same scans), without the Slurm arrays; Nextflow runs
# per_scan.sh on each batch instead.
#
# Usage (Nextflow runs it; STORAGE must be set):
#   scan_tasks.sh RUN BATCH_SCANS BATCH_FILES SOLO_FILES
#     BATCH_SCANS  at most this many scans in one batch
#     BATCH_FILES  ... and at most this many files in one batch
#     SOLO_FILES   a scan with more files than this is a batch of its own, with more memory
# Writes in data/estimator/<RUN>/: cube_tasks.tsv and remove_tasks.tsv (one line per scan: scan,
# target, group, unit, unit folder, volume folder, id; the two are the same list, under the names the
# estimator page and the original scripts read). In the task folder: batches.tsv (first line, last
# line, files, solo 0/1).
# Results of scans no longer listed are removed from cube/ and remove/, so every file counts once.
# Reads only the scans' status files and the run's folder layout: nothing is recalled.

set -uo pipefail
umask 077

# Arguments and folders
if [[ $# -ne 4 ]]; then echo "Usage: scan_tasks.sh RUN BATCH_SCANS BATCH_FILES SOLO_FILES" >&2; exit 1; fi
RUN="$1"; BS="$2"; BF="$3"; SOLO="$4"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
RUN_DIR="$STORAGE/data/scans/$RUN"; OUT="$STORAGE/data/estimator/$RUN"
[[ -f "$OUT/extra_copies.tsv.gz" ]] || { echo "ERROR: no copies for $RUN ($OUT/extra_copies.tsv.gz): the copies step comes first" >&2; exit 1; }
mkdir -p "$OUT/cube" "$OUT/remove" || exit 1

# The volumes scanned in this run (top-level folders), to spot a share also scanned under /team_folders
TARGETS="$(for D in "$RUN_DIR"/*/; do basename "$D"; done)"

# One line per scan, as 02_cube.sbatch and 01_remove_packages.sbatch list them, plus its file count
# (from the scan's status.tsv; 0 if there is none) for the batches. Left out: recall checks, sudo work
# folders, resume/ pieces, Mac ._ files, and the second mount of a share.
find "$RUN_DIR" -name 'scan_*.tsv.gz' ! -name '._*' -not -path '*/recall_check/*' -not -path '*_sudo_work/*' -not -path '*/resume/*' | LC_ALL=C sort \
  | while IFS= read -r S; do
      REL="${S#$RUN_DIR/}"; IFS=/ read -r -a P <<< "$(dirname "$REL")"
      T="${P[0]}"; TROOT="$(cut -f1 "$RUN_DIR/$T/target.txt")"
      if [[ "$T" == team_folders && "${P[1]}" == people ]] && grep -qx "${P[2]}" <<< "$TARGETS"; then echo "same share mounted twice, left out: $REL" >&2; continue; fi
      if [[ "${P[1]}" == _other ]]; then G="."; U="_other"; UROOT="$TROOT"
      elif [[ "${P[1]}" == people ]]; then G="."; U="${P[2]}"; UROOT="$TROOT/$U"
      elif [[ "${P[1]}" == by_group ]]; then G="${P[2]}"; U="${P[4]}"; UROOT="$TROOT/$G/$U"
      else echo "WARNING: unexpected scan location, left out: $REL" >&2; continue; fi
      N="$(LC_ALL=C awk -F'\t' 'NR == 2 { print $3 + 0 }' "$(dirname "$S")/status.tsv" 2> /dev/null)"
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$S" "$T" "$G" "$U" "$UROOT" "$TROOT" "$(dirname "$REL" | tr '/' '+')" "${N:-0}"
    done > tasks_with_files.tsv
cut -f1-7 tasks_with_files.tsv > "$OUT/cube_tasks.tsv"
cp "$OUT/cube_tasks.tsv" "$OUT/remove_tasks.tsv"
N=$(wc -l < "$OUT/cube_tasks.tsv" | tr -d ' ')
[[ "$N" -gt 0 ]] || { echo "ERROR: no scans in $RUN_DIR" >&2; exit 1; }

# Per-scan results of scans no longer listed (e.g. a share's second mount, or a resume piece read by an
# earlier run) are removed, so the page and the packages count every file once
cut -f7 "$OUT/cube_tasks.tsv" | LC_ALL=C sort -u > ids.txt
for D in cube remove; do
  find "$OUT/$D" \( -name '*.rds' -o -name '*.small' \) ! -name '._*' | while IFS= read -r R; do
    B="$(basename "$R")"; grep -qxF "${B%.*}" ids.txt || { echo "removing result of a scan no longer listed: $D/$B"; rm -f "$R"; }
  done
done

# Batches: consecutive lines, at most BS scans and BF files; a scan over SOLO files on its own
LC_ALL=C awk -F'\t' -v OFS='\t' -v bs="$BS" -v bf="$BF" -v solo="$SOLO" '
  # the batch so far ends at the line before this one
  function flush() { if (n > 0) print first, NR - 1, f, 0; n = 0; f = 0 }
  { files = $8 + 0
    if (files > solo) { flush(); print NR, NR, files, 1; next }
    if (n > 0 && (n >= bs || f + files > bf)) flush()
    if (n == 0) first = NR
    n++; f += files }
  END { if (n > 0) print first, NR, f, 0 }' tasks_with_files.tsv > batches.tsv
echo "$RUN: $N scans in $(wc -l < batches.tsv | tr -d ' ') batches ($(LC_ALL=C awk -F'\t' '$4 == 1' batches.tsv | wc -l | tr -d ' ') large scans on their own)"
