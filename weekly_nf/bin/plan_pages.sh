#!/bin/bash
# Plan the owner or Lab/Team pages of a run for Nextflow: the "prepare" and the memory plan of
# owner_pages_v2 (02_owner_pages.sbatch / 02_lab_pages.sbatch), without submitting anything.
#
# Usage (Nextflow runs it; STORAGE must be set):
#   plan_pages.sh owner|lab RUN BUILDERS MAX_GB
#     BUILDERS  the pipeline's builders folder (scripts/ and rules/), copied once into reports/<RUN>/_build
#     MAX_GB    pages that would need more memory are listed in the log and left out
# Writes reports/<RUN>/owner_pages/owners.tsv (or lab_pages/labs.tsv), the list 02a_build_owner.sh
# reads, and in the task folder plan.tsv: kind, task (line in that list), memory in GB, name, files.
# Memory, as in v2: 10 GB per million files plus 4, in doubling steps from 16 GB; splits over 5 million
# files have their small files combined by build_tabs.R and are planned at 2 GB per million plus 16.
# Reads only the split lists: nothing is recalled.

set -uo pipefail
umask 077

# Arguments and folders
if [[ $# -ne 4 ]]; then echo "Usage: plan_pages.sh owner|lab RUN BUILDERS MAX_GB" >&2; exit 1; fi
KIND="$1"; RUN="$2"; BUILDERS="$3"; MAX="$4"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
BUILD="$STORAGE/reports/$RUN/_build"
case "$KIND" in
  owner) SPLIT="$STORAGE/data/by_owner/$RUN/owners.tsv"; OUT="$STORAGE/reports/$RUN/owner_pages"; LIST="$OUT/owners.tsv"; H=owner ;;
  lab)   SPLIT="$STORAGE/data/by_lab/$RUN/labs.tsv";     OUT="$STORAGE/reports/$RUN/lab_pages";   LIST="$OUT/labs.tsv";   H=lab ;;
  *) echo "ERROR: kind must be owner or lab, got: $KIND" >&2; exit 1 ;;
esac
[[ -f "$SPLIT" ]] || { echo "ERROR: no split for $RUN: $SPLIT" >&2; exit 1; }

# The run's frozen builders and rules: copied once, so every page of a run uses the same code (an
# existing copy, e.g. 261118's, is kept). A lock keeps the owner and lab steps from copying at once.
if [[ ! -f "$BUILD/rules/cleanup_rules.yaml" ]]; then
  mkdir -p "$STORAGE/reports/$RUN" || exit 1
  while ! mkdir "$STORAGE/reports/$RUN/.build_lock" 2> /dev/null; do sleep 5; done
  trap 'rmdir "$STORAGE/reports/$RUN/.build_lock" 2> /dev/null' EXIT
  if [[ ! -f "$BUILD/rules/cleanup_rules.yaml" ]]; then
    mkdir -p "$BUILD.tmp/scripts" "$BUILD.tmp/rules" || exit 1
    cp "$BUILDERS"/scripts/* "$BUILD.tmp/scripts/" && cp "$BUILDERS/rules/cleanup_rules.yaml" "$BUILD.tmp/rules/" \
      || { echo "ERROR: could not copy the builders into $BUILD" >&2; exit 1; }
    (cd "$BUILD.tmp" && sha256sum scripts/* rules/* > SHA256SUMS)
    mv "$BUILD.tmp" "$BUILD" || exit 1
    echo "Copied the builders and rules (version $(LC_ALL=C awk '/^version:/ { print $2; exit }' "$BUILD/rules/cleanup_rules.yaml")) into $BUILD"
  fi
fi

# The list the page builder reads: name, split file, files, bytes, page folder (= split file name)
mkdir -p "$OUT/logs" || exit 1
{ printf '%s\tfile\tfiles\tbytes\tdir\n' "$H"
  # (carriage returns left in Lab/Team names by older lab tables are dropped: Nextflow reads one as a line end)
  LC_ALL=C awk -F'\t' -v OFS='\t' 'NR > 1 { gsub(/\r/, ""); d = $2; sub(/\.tsv\.gz$/, "", d); print $1, $2, $3, $4, d }' "$SPLIT"; } > "$LIST"

# One line per page with its memory; pages over MAX_GB are named in the log and left out
LC_ALL=C awk -F'\t' -v OFS='\t' -v kind="$KIND" -v max="$MAX" -v per="${GB_PER_M:-10}" -v la="${LUMP_ABOVE:-5000000}" -v lp="${LUMP_GB_PER_M:-2}" '
  NR > 1 { need = ($3 > la) ? $3 / 1e6 * lp + 16 : $3 / 1e6 * per + 4; m = 16; while (m < need) m *= 2
           if (m > max) { printf "Left out (needs %d GB, more than %d): %s, %d files\n", m, max, $1, $3 > "/dev/stderr"; next }
           print kind, NR - 1, m, $1, $3 }' "$LIST" > plan.tsv
echo "$KIND pages for $RUN: $(wc -l < plan.tsv | tr -d ' ') planned ($(cut -f3 plan.tsv | sort -n | uniq -c | LC_ALL=C awk '{ printf "%s%d x %d GB", s, $1, $2; s = ", " }'))"
