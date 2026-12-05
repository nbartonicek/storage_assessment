#!/bin/bash
# One batch of per-scan work for the estimator (cube) or the removal packages (remove): the array task
# of scripts/estimator_v2/02_cube.sbatch or scripts/remove_v1/01_remove_packages.sbatch, unchanged, run
# for every line of the batch. New for weekly_nf (Nextflow runs one per batch from scan_tasks.sh).
#
# Usage (Nextflow runs it; STORAGE must be set):
#   per_scan.sh cube|remove RUN FIRST LAST
#     FIRST LAST  lines of data/estimator/<RUN>/cube_tasks.tsv (or remove_tasks.tsv), counted from 1
# Results: data/estimator/<RUN>/cube/<id>.rds and .small, or remove/<id>.rds. A result newer than its
# scan is kept. Reads only scan files and the run's copies list: nothing is recalled.

set -uo pipefail
umask 077

# Arguments, folders and the R scripts beside this one
if [[ $# -ne 4 || ! "$1" =~ ^(cube|remove)$ ]]; then echo "Usage: per_scan.sh cube|remove RUN FIRST LAST" >&2; exit 1; fi
KIND="$1"; RUN="$2"; FIRST="$3"; LAST="$4"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
BIN="$(cd "$(dirname "$0")" && pwd)"
OUT="$STORAGE/data/estimator/$RUN"
LIST="$OUT/${KIND}_tasks.tsv"
for f in "$LIST" "$OUT/extra_copies.tsv.gz" "$BIN/${KIND}_one.R"; do [[ -f "$f" ]] || { echo "ERROR: not found: $f" >&2; exit 1; }; done
mkdir -p "$OUT/$KIND" || exit 1
# The scan date, as the original tasks use it
NOW="20${RUN:0:2}-${RUN:2:2}-${RUN:4:2}"

# Each scan of the batch in turn. A failed scan doesn't stop the others; the batch then ends with an
# error, and Nextflow's retry (with more memory) redoes only the failed ones (finished ones are kept)
LC_ALL=C awk -v a="$FIRST" -v b="$LAST" 'NR >= a && NR <= b' "$LIST" > batch.tsv
FAILED=0
while IFS=$'\t' read -r SCAN TARGET GROUP UNIT UNIT_ROOT TARGET_ROOT ID; do
  DEST="$OUT/$KIND/$ID.rds"
  if [[ -f "$DEST" && "$DEST" -nt "$SCAN" ]]; then echo "$ID: up to date"; continue; fi
  Rscript --vanilla "$BIN/${KIND}_one.R" "$SCAN" "$DEST.tmp" "$TARGET" "$GROUP" "$UNIT" "$UNIT_ROOT" "$TARGET_ROOT" \
    "$OUT/extra_copies.tsv.gz" "$NOW" || { echo "ERROR: $ID failed" >&2; FAILED=$((FAILED + 1)); rm -f "$DEST.tmp" "$DEST.tmp.small"; continue; }
  # cube: the small-files summary goes beside the result; remove: it is not used
  if [[ "$KIND" == cube ]]; then mv -f "$DEST.tmp.small" "$OUT/cube/$ID.small" || exit 1; else rm -f "$DEST.tmp.small"; fi
  mv -f "$DEST.tmp" "$DEST" && echo "$ID: done" || exit 1
done < batch.tsv
if [[ $FAILED -gt 0 ]]; then echo "ERROR: $FAILED scan(s) of lines $FIRST-$LAST failed" >&2; exit 1; fi
