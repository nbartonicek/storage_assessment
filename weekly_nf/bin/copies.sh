#!/bin/bash
# Frozen copy for weekly_nf (from scripts/estimator_v2/01_copies.sbatch): Nextflow runs it (STORAGE set);
# awk with LC_ALL=C. Fixed here: resume/ pieces and Mac ._ files are left out of the scans, as in every
# other step (the original read a resumed scan twice, so its files looked like copies of themselves).
# Usage: copies.sh RUN THREADS
# Estimator, step 1: which large files are extra copies, across ALL volumes of one scan run.
# Every file of 1 GB or more, from every scan of data/scans/<RUN>/, is listed with its name, size,
# date and path. Files with the same name and size are copies of each other; of each set, the copy
# in /pipeline (the repository) is kept if there is one, else the oldest. Every other copy's path
# goes into data/estimator/<RUN>/extra_copies.tsv.gz, which step 2 uses to flag them.
# Hard links count once; /team_folders/<x> is skipped when /<x> is also scanned (same share).
# Reads only scan files, never the scanned folders, so nothing can be recalled.
#
# Usage, from this folder (scripts/estimator_v2), in sinteractive with `mamba activate r_env`:
#   sbatch 01_copies.sbatch YYMMDD          (the job inherits r_env)

set -uo pipefail
umask 077

# Arguments and folders
if [[ $# -ne 2 || ! "$1" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "Usage: copies.sh RUN THREADS" >&2; exit 1; fi
RUN="$1"; THREADS="$2"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
RUN_DIR="$STORAGE/data/scans/$RUN"
OUT="$STORAGE/data/estimator/$RUN"
if [[ ! -d "$RUN_DIR" ]]; then echo "ERROR: no run $RUN in $STORAGE/data/scans" >&2; exit 1; fi
if ! command -v Rscript > /dev/null; then echo "ERROR: R not available: activate r_env before submitting" >&2; exit 1; fi
mkdir -p "$OUT/big_parts" || exit 1

# The scans: all finished ones, minus /team_folders/<x> when <x> is also a target (and minus resume/
# pieces, already merged into their folder's scan, and Mac ._ files)
TARGETS="$(for D in "$RUN_DIR"/*/; do basename "$D"; done)"
find "$RUN_DIR" -name 'scan_*.tsv.gz' ! -name '._*' -not -path '*/recall_check/*' -not -path '*_sudo_work/*' -not -path '*/resume/*' | sort \
  | while IFS= read -r S; do
      REL="${S#$RUN_DIR/}"
      if [[ "$REL" == team_folders/people/* ]] && grep -qx "$(echo "$REL" | cut -d/ -f3)" <<< "$TARGETS"; then continue; fi
      echo "$S"
    done > "$OUT/scans.list"
echo "$(date '+%H:%M') $(wc -l < "$OUT/scans.list") scans"

# Files of 1 GB or more from one scan: target, group, unit, size, mtime, inode, nlinks, name, path.
# Labels from where the scan sits, as in full_scan_v1/04_analyse. Only scans newer than their part.
export RUN_DIR OUT
big() {
  local S="$1" REL T G U ID
  REL="${S#$RUN_DIR/}"; IFS=/ read -r -a P <<< "$(dirname "$REL")"
  T="${P[0]}"
  if [[ "${P[1]}" == _other ]]; then G="."; U="_other"
  elif [[ "${P[1]}" == people ]]; then G="."; U="${P[2]}"
  elif [[ "${P[1]}" == by_group ]]; then G="${P[2]}"; U="${P[4]}"
  else echo "ERROR: unexpected scan location: $REL" >&2; return 1; fi
  ID="$(dirname "$REL" | tr '/' '+')"
  [[ -f "$OUT/big_parts/$ID.tsv" && "$OUT/big_parts/$ID.tsv" -nt "$S" ]] && return 0
  gzip -dc "$S" | LC_ALL=C awk -F'\t' -v OFS='\t' -v T="$T" -v G="$G" -v U="$U" '
    NR == 1 || $1 < 1073741824 { next }
    { p = $7; for (i = 8; i <= NF; i++) p = p " " $i; n = split(p, a, "/"); print T, G, U, $1, $3, $4, $5, a[n], p }' \
    > "$OUT/big_parts/$ID.tsv.tmp" && mv -f "$OUT/big_parts/$ID.tsv.tmp" "$OUT/big_parts/$ID.tsv" \
    || { echo "ERROR: could not read $S" >&2; return 1; }
}
export -f big
tr '\n' '\0' < "$OUT/scans.list" | xargs -0 -r -n 1 -P "$THREADS" bash -c 'big "$0"' \
  || { echo "ERROR: some scans could not be read" >&2; exit 1; }
echo "$(date '+%H:%M') listed files of 1 GB or more; finding copies"

# Copies: same name and size. Keep the /pipeline copy if any, else the oldest; the rest are extra.
# A part from a scan that is no longer in the list (e.g. a skipped duplicate mount) is left out.
Rscript --vanilla - "$OUT" <<'R'
suppressMessages(library(data.table))
out <- commandArgs(TRUE)[1]
ids <- gsub("/", "+", dirname(sub(paste0("^.*/data/scans/[^/]+/"), "", readLines(file.path(out, "scans.list")))))
parts <- file.path(out, "big_parts", paste0(ids, ".tsv"))
parts <- parts[file.exists(parts) & file.size(parts) > 0]
x <- rbindlist(lapply(parts, fread, sep = "\t", quote = "", header = FALSE,
                      col.names = c("target", "group", "unit", "size", "mtime", "inode", "nlinks", "name", "path"),
                      colClasses = list(character = c(1:9))))
# A file name holding a line break splits its line: the piece after the break has no size. Such
# pieces are dropped; sizes, dates and link counts are numbers again
x <- x[grepl("^[0-9]+(\\.[0-9]+)?$", size)]
x[, `:=`(size = as.numeric(size), mtime = as.numeric(mtime), nlinks = as.numeric(nlinks))]
# Hard links are one file: once per inode within a volume
x <- x[!(nlinks > 1 & duplicated(x[, .(target, inode)]))]
x[, repo := as.integer(target == "pipeline")]
setorder(x, name, size, -repo, mtime)
x[, extra := duplicated(x[, .(name, size)])]
fwrite(x[extra == TRUE, .(path)], file.path(out, "extra_copies.tsv.gz"), sep = "\t", quote = FALSE)
cat(sprintf("%d files of 1 GB or more, %.1f TiB; %d extra copies, %.1f TiB\n",
            nrow(x), sum(x$size) / 1024^4, sum(x$extra), sum(x$size[x$extra]) / 1024^4))
R
echo "$(date '+%H:%M') done: $OUT/extra_copies.tsv.gz"
