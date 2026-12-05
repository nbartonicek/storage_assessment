#!/bin/bash
# Frozen copy for weekly_nf (from scripts/fastq_v1/01_fastq_db.sbatch): Nextflow runs it (STORAGE set),
# with R from the active environment and 01b_fastq_summary.R beside it; awk with LC_ALL=C.
# Build the FASTQ database of one dated scan run: every *.fastq / *.fq (optionally .gz, .bz2,
# .ora) in every scan of data/scans/<RUN>/, with its volume, owner, size, date and path.
# Reads only the scan files (lists of names and sizes), never the scanned folders, so nothing
# can be recalled. Safe to repeat: scans already done are skipped, so run it again after more
# scans finish.
#
# Usage, from this folder (scripts/fastq_v1), in sinteractive:
#   sbatch 01_fastq_db.sbatch YYMMDD          (or: bash 01_fastq_db.sbatch YYMMDD [THREADS])
# Output: data/fastq/<RUN>/fastq_files.tsv.gz
#   columns: target group unit owner size_bytes mtime_epoch inode nlinks name path
# Then the report's summary tables (01b_fastq_summary.R): data/fastq/<RUN>/summary/
# Memory is for that last step (the whole database in R, about 10-15 GB at 8.5 M files).

set -uo pipefail
umask 077
# R from the active environment (the pipeline checks it before it starts), the summary script beside this one
BIN="$(cd "$(dirname "$0")" && pwd)"
RSCRIPT="$(command -v Rscript)" || { echo "ERROR: Rscript not found: activate r_env" >&2; exit 1; }
[[ -f "$BIN/01b_fastq_summary.R" ]] || { echo "ERROR: 01b_fastq_summary.R not found beside this script" >&2; exit 1; }

# Arguments and folders
if [[ $# -lt 1 || ! "$1" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "Usage: sbatch 01_fastq_db.sbatch YYMMDD [THREADS]" >&2; exit 1; fi
RUN="$1"; THREADS="${2:-${SLURM_CPUS_PER_TASK:-4}}"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
RUN_DIR="$STORAGE/data/scans/$RUN"
OUT="$STORAGE/data/fastq/$RUN"
if [[ ! -d "$RUN_DIR" ]]; then echo "ERROR: no run $RUN in $STORAGE/data/scans" >&2; exit 1; fi
mkdir -p "$OUT/parts" || exit 1

# One scan -> its FASTQ lines. Labels come from where the scan sits, as in 04_analyse:
#   <target>/people/<unit>/scan_*                    group "."
#   <target>/by_group/<group>/people/<unit>/scan_*   depth-2 target
#   <target>/_other/scan_*                            loose files, unit "_other"
# Scan columns: size, alloc_blocks, mtime, inode, nlinks, owner, path (last; a name holding a
# tab is joined back). A part is remade only if its scan is newer; written to .tmp first.
export RUN_DIR OUT
one() {
  local SCAN="$1" REL T G U ID
  REL="${SCAN#$RUN_DIR/}"; IFS=/ read -r -a P <<< "$(dirname "$REL")"
  T="${P[0]}"
  if [[ "${P[1]}" == _other ]]; then G="."; U="_other"
  elif [[ "${P[1]}" == people ]]; then G="."; U="${P[2]}"
  elif [[ "${P[1]}" == by_group ]]; then G="${P[2]}"; U="${P[4]}"
  else echo "ERROR: unexpected scan location: $REL" >&2; return 1; fi
  ID="$(dirname "$REL" | tr '/' '+')"
  [[ -f "$OUT/parts/$ID.tsv" && "$OUT/parts/$ID.tsv" -nt "$SCAN" ]] && return 0
  gzip -dc "$SCAN" | LC_ALL=C awk -F'\t' -v OFS='\t' -v T="$T" -v G="$G" -v U="$U" '
    NR == 1 { next }
    {
      p = $7; for (i = 8; i <= NF; i++) p = p " " $i          # path, re-joined if it held a tab
      lp = tolower(p)
      if (lp !~ /\.(fastq|fq)(\.gz|\.bz2|\.ora)?$/) next
      n = split(p, a, "/")
      print T, G, U, $6, $1, $3, $4, $5, a[n], p
    }' > "$OUT/parts/$ID.tsv.tmp" \
    && mv -f "$OUT/parts/$ID.tsv.tmp" "$OUT/parts/$ID.tsv" || { echo "ERROR: could not read $SCAN" >&2; return 1; }
}
export -f one

# Every finished scan of the run. Left out: recall checks, sudo work folders, and resume/ (the working
# pieces of a resumed scan, already merged into that folder's scan_*.tsv.gz; reading them too would
# list the same files twice, as happened with pathology/people/NGS)
# Also left out: a share mounted twice, /team_folders/<x> when /<x> is itself scanned (the same
# files under a second path, which would look like copies of themselves)
SCANS="$OUT/scans.list0"
TARGETS="$(for D in "$RUN_DIR"/*/; do basename "$D"; done)"
find "$RUN_DIR" -name 'scan_*.tsv.gz' ! -name '._*' -not -path '*/recall_check/*' -not -path '*_sudo_work/*' \
  -not -path '*/resume/*' -print0 | while IFS= read -r -d '' S; do
    R="${S#$RUN_DIR/}"
    if [[ "$R" == team_folders/people/* ]] && grep -qxF "$(echo "$R" | cut -d/ -f3)" <<< "$TARGETS"; then
      echo "left out (share also scanned as /$(echo "$R" | cut -d/ -f3)): $R" >&2; continue
    fi
    printf '%s\0' "$S"
  done > "$SCANS"
N=$(tr -cd '\0' < "$SCANS" | wc -c | tr -d ' ')
echo "$(date '+%H:%M') reading $N scan(s) with $THREADS at once"
xargs -0 -r -n 1 -P "$THREADS" bash -c 'one "$0"' < "$SCANS" || echo "WARNING: some scans could not be read (see above)" >&2

# Remove parts whose scan is no longer in the list (e.g. from resume/ pieces read by an earlier run),
# so each scan is in the table exactly once
KEEP="$OUT/parts_keep.txt"
while IFS= read -r -d '' S; do R="${S#$RUN_DIR/}"; D="$(dirname "$R")"; echo "${D//\//+}.tsv"; done < "$SCANS" | sort -u > "$KEEP"
find "$OUT/parts" -name '*.tsv' ! -name '._*' | while IFS= read -r P; do
  grep -qxF "$(basename "$P")" "$KEEP" || { echo "removing part of a scan no longer listed: $(basename "$P")"; rm -f "$P"; }
done

# One table for the run (._* are helper files a Mac leaves on network shares)
echo "$(date '+%H:%M') joining parts"
{
  printf 'target\tgroup\tunit\towner\tsize_bytes\tmtime_epoch\tinode\tnlinks\tname\tpath\n'
  find "$OUT/parts" -name '*.tsv' ! -name '._*' -print0 | sort -z | xargs -0 -r cat
} | gzip > "$OUT/fastq_files.tsv.gz.tmp" && mv -f "$OUT/fastq_files.tsv.gz.tmp" "$OUT/fastq_files.tsv.gz"
echo "$(date '+%H:%M') done: $(gzip -dc "$OUT/fastq_files.tsv.gz" | tail -n +2 | wc -l | tr -d ' ') FASTQ files in $OUT/fastq_files.tsv.gz"

# The report's summary tables: copies, copy to keep and duplicates, worked out once here so the
# report (fastq_duplicates.Rmd) only reads small tables
echo "$(date '+%H:%M') summarising for the report"
"$RSCRIPT" "$BIN/01b_fastq_summary.R" "$OUT" || { echo "ERROR: summary failed; the database itself is complete" >&2; exit 1; }
