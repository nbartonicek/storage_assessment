#!/bin/bash
# Frozen copy for weekly_nf (from scripts/full_scan_v1/04_analyse.sbatch); only how it finds the storage
# folder (STORAGE, set by Nextflow) and the scripts beside it (BIN) differ from the original.
#SBATCH -J analyse_run
#SBATCH --partition=rhel_short
#SBATCH --time=0-08:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=32G
#SBATCH -o ../../data/scans/logs/04_%j.log
#SBATCH --mail-type=END,FAIL
# Analyse one dated run of 01_scan_jobs.sh. Reads only the scan files and status files in
# ../data/scans/<YYMMDD>/ and never touches the scanned folders, so nothing can be recalled.
# Results: ../reports/<YYMMDD>/tables/ (the HTML pages will be built from these).
#
# Usage, from the full_scan_v1 folder, in sinteractive with R loaded (or wrapped in sbatch):
#   bash 04_analyse.sbatch YYMMDD [THREADS]
#   sbatch 04_analyse.sbatch YYMMDD          (as a batch job; load R before submitting)
# THREADS scans are streamed at once (default: SLURM_CPUS_PER_TASK, else 4).
# Safe to repeat: scans already aggregated are skipped, so run it again after more scans finish.
#
# Steps:
#   1. every scan once through 04a_aggregate_scan.awk          -> tables/parts/<one per scan>.tsv
#   2. parts joined                                              -> tables/aggregate.tsv.gz
#   3. status of every scan job and everything not scanned       -> tables/jobs.tsv, tables/not_scanned.tsv
#   4. summary tables (04b_summarise_run.R)                      -> tables/by_*.tsv

set -uo pipefail
umask 077
BIN="$(cd "$(dirname "$0")" && pwd)"

# Arguments and folders
if [[ $# -lt 1 || ! "$1" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "Usage: bash 04_analyse.sbatch YYMMDD[_name] [THREADS]" >&2; exit 1; fi
RUN="$1"; THREADS="${2:-${SLURM_CPUS_PER_TASK:-4}}"
if [[ ! -f "$BIN/04a_aggregate_scan.awk" || ! -f "$BIN/04b_summarise_run.R" ]]; then echo "ERROR: 04a and 04b not found beside this script" >&2; exit 1; fi
if ! command -v Rscript > /dev/null; then echo "ERROR: R is not available. Load R, then run again." >&2; exit 1; fi
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
RUN_DIR="$STORAGE/data/scans/$RUN"
OUT="$STORAGE/reports/$RUN/tables"
if [[ ! -d "$RUN_DIR" ]]; then echo "ERROR: no run $RUN in $STORAGE/data/scans" >&2; exit 1; fi
mkdir -p "$OUT/parts" || exit 1

# Step 1: labels from where each scan sits:
#   <target>/people/<unit>/scan_*            depth-1 target, group "."
#   <target>/by_group/<group>/people/<unit>/scan_*    depth-2 target
#   <target>/_other/scan_*                   loose files and odd-named folders
# A part is remade only if its scan is newer. Written to .tmp first, so a stopped run is redone.
export RUN_DIR OUT AWK="$BIN/04a_aggregate_scan.awk"
one() {
  local SCAN="$1" REL T G U ID
  REL="${SCAN#$RUN_DIR/}"; IFS=/ read -r -a P <<< "$(dirname "$REL")"
  T="${P[0]}"
  if [[ "${P[1]}" == _other ]]; then G="."; U="_other"
  elif [[ "${P[1]}" == people ]]; then G="."; U="${P[2]}"
  elif [[ "${P[1]}" == by_group ]]; then G="${P[2]}"; U="${P[4]}"
  else echo "ERROR: unexpected scan location: $REL" >&2; return 1; fi
  ID="$(dirname "$REL" | tr '/' '+')"
  [[ -s "$OUT/parts/$ID.tsv" && "$OUT/parts/$ID.tsv" -nt "$SCAN" ]] && return 0
  gzip -dc "$SCAN" | LC_ALL=C awk -v TARGET="$T" -v GROUP="$G" -v UNIT="$U" -v BAD="$OUT/parts/$ID.bad" -f "$AWK" > "$OUT/parts/$ID.tsv.tmp" \
    && mv -f "$OUT/parts/$ID.tsv.tmp" "$OUT/parts/$ID.tsv" || { echo "ERROR: could not aggregate $SCAN" >&2; return 1; }
}
export -f one
# Every finished scan of the run. Left out: recall checks, sudo work folders, and resume/ (the working
# pieces of a resumed scan, already merged into that folder's scan_*.tsv.gz; reading them too would
# count the same files twice, as happened with pathology/people/NGS)
SCANS="$OUT/scans.list0"
# The volumes scanned in this run (top-level folders), to spot a share also scanned under /team_folders
TARGETS="$(for D in "$RUN_DIR"/*/; do basename "$D"; done)"
# Also left out: /team_folders/<x> when /<x> is scanned too (the same share mounted twice; the parts
# step below then removes its old part)
find "$RUN_DIR" -name 'scan_*.tsv.gz' ! -name '._*' -not -path '*/recall_check/*' -not -path '*_sudo_work/*' \
  -not -path '*/resume/*' -print0 \
  | while IFS= read -r -d '' S; do
      R="${S#$RUN_DIR/}"
      if [[ "$R" == team_folders/people/* ]] && grep -qx "$(echo "$R" | cut -d/ -f3)" <<< "$TARGETS"; then echo "same share mounted twice, left out: $R" >&2; continue; fi
      printf '%s\0' "$S"
    done > "$SCANS"
N_SCANS=$(tr -cd '\0' < "$SCANS" | wc -c | tr -d ' ')
echo "$(date '+%H:%M') aggregating $N_SCANS scan(s) with $THREADS at once"
xargs -0 -r -n 1 -P "$THREADS" bash -c 'one "$0"' < "$SCANS" || echo "WARNING: some scans could not be aggregated (see above)" >&2

# Remove parts (and their .bad files) whose scan is no longer in the list, e.g. from resume/ pieces
# read by an earlier run, so each scan is counted exactly once
KEEP="$OUT/parts_keep.txt"
while IFS= read -r -d '' S; do R="${S#$RUN_DIR/}"; D="$(dirname "$R")"; echo "${D//\//+}"; done < "$SCANS" | sort -u > "$KEEP"
find "$OUT/parts" -name '*.tsv' ! -name '._*' | while IFS= read -r P; do
  ID="$(basename "$P" .tsv)"
  grep -qxF "$ID" "$KEEP" || { echo "removing part of a scan no longer listed: $ID"; rm -f "$P" "$OUT/parts/$ID.bad"; }
done

# Step 2: one table for the run. Parts with no rows (empty scans) add nothing.
echo "$(date '+%H:%M') joining parts"
{
  printf 'target\tgroup\tunit\towner\tyear\text\tsize_class\tstubbed\tfiles\tbytes\talloc_bytes\n'
  # ._* are helper files a Mac leaves on network shares, not parts
  find "$OUT/parts" -name '*.tsv' ! -name '._*' -print0 | sort -z | xargs -0 -r cat
} | gzip > "$OUT/aggregate.tsv.gz.tmp" && mv -f "$OUT/aggregate.tsv.gz.tmp" "$OUT/aggregate.tsv.gz"

# Step 3: every scan job's status (one row per unit, including no access, failed, not started)
# and everything the run noted as not scanned, with target and group
echo "$(date '+%H:%M') collecting job status"
{
  printf 'target\tgroup\tunit\tstate\tfiles\tproblems\tscan\tjob\tstarted\tfinished\tnote\n'
  for TDIR in "$RUN_DIR"/*/; do
    T="$(basename "$TDIR")"; [[ -f "$TDIR/groups.list" ]] || continue
    while IFS= read -r G; do
      GDIR="$TDIR"; [[ "$G" != . ]] && GDIR="$TDIR/by_group/$G"
      while IFS= read -r U; do
        S="$GDIR/people/$U/status.tsv"
        if [[ -f "$S" ]]; then printf '%s\t%s\t' "$T" "$G"; sed -n 2p "$S"
        else printf '%s\t%s\t%s\tnot_started\t\t\t\t\t\t\t\n' "$T" "$G" "$U"; fi
      done < "$TDIR/groups/$G.list"
    done < "$TDIR/groups.list"
    if [[ -f "$TDIR/_other/status.tsv" ]]; then printf '%s\t.\t' "$T"; sed -n 2p "$TDIR/_other/status.tsv"
    else printf '%s\t.\t_other\tnot_started\t\t\t\t\t\t\t\n' "$T"; fi
  done
} > "$OUT/jobs.tsv"
{
  printf 'target\tpath\treason\n'
  for TDIR in "$RUN_DIR"/*/; do
    [[ -f "$TDIR/not_scanned.tsv" ]] && tail -n +2 "$TDIR/not_scanned.tsv" | sed "s|^|$(basename "$TDIR")\t|"
  done
} > "$OUT/not_scanned.tsv"

# Unreadable scan lines (names holding line breaks), per scan
{
  printf 'scan\tbad_lines\n'
  for f in "$OUT"/parts/*.bad; do [[ -e "$f" ]] && printf '%s\t%s\n' "$(basename "$f" .bad)" "$(cat "$f")"; done
} > "$OUT/bad_lines.tsv"

# Step 4: summary tables
echo "$(date '+%H:%M') summarising"
Rscript "$BIN/04b_summarise_run.R" "$OUT" || exit 1
echo "$(date '+%H:%M') done: $OUT"
