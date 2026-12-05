#!/bin/bash
# Frozen copy for weekly_nf (from scripts/lab_pages_v1/01_split_by_lab.sbatch); only how it finds the storage folder (STORAGE,
# set by Nextflow) and the scripts beside it changed; resume/ pieces and ._ files are left out, as in 04_analyse.
#SBATCH -J split_lab
#SBATCH --partition=rhel_short
#SBATCH --time=0-08:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=16G
#SBATCH -o ../../data/scans/logs/split_lab_%j.log
#SBATCH --mail-type=END,FAIL
# Split one dated scan run by Lab/Team: every file goes into data/by_lab/<RUN>/<lab>.tsv.gz, in the
# same columns as a scan, so the page builders read it as a scan.
#
# Which Lab/Team a file belongs to: the folder view of the people-by-lab collation
# (reports/<RUN>/people_by_lab/tables/folder_view_owner_unit.tsv), as in the estimator: a file counts
# to its owner's Lab/Team, except that Core Bioinformatics files count to the Lab/Team of the folder
# holding them. That table gives a Lab/Team per owner and scanned folder (unit); a file is matched to
# the deepest unit folder its path starts with (/researchers/<person>, /scratch/users/<person>, ...).
#
# Reads the per-owner split (data/by_owner/<RUN>, from ../owner_pages_v1/01_split_by_owner.sbatch),
# which already leaves out the duplicate /team_folders mounts. Reads only scan lines, never the
# scanned folders, so nothing can be recalled.
#
# Runs in parallel: every owner file, THREADS at once, goes into one compressed piece per Lab/Team;
# then each Lab/Team's pieces are joined behind one header (joined gzip files are one gzip file).
#
# Usage, from this folder (scripts/lab_pages_v1), in sinteractive, after the collation for RUN:
#   sbatch 01_split_by_lab.sbatch YYMMDD          (or: bash 01_split_by_lab.sbatch YYMMDD [THREADS])
# Output: data/by_lab/<RUN>/<lab>.tsv.gz and data/by_lab/<RUN>/labs.tsv (lab, file, files, bytes)

set -uo pipefail
umask 077

# Arguments and folders
if [[ $# -lt 1 || ! "$1" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "Usage: sbatch 01_split_by_lab.sbatch YYMMDD [THREADS]" >&2; exit 1; fi
RUN="$1"; THREADS="${2:-${SLURM_CPUS_PER_TASK:-4}}"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
RUN_DIR="$STORAGE/data/scans/$RUN"
BY_OWNER="$STORAGE/data/by_owner/$RUN"
MAP="$STORAGE/reports/$RUN/people_by_lab/tables/folder_view_owner_unit.tsv"
OUT="$STORAGE/data/by_lab/$RUN"
WORK="$OUT.work"
for f in "$BY_OWNER/owners.tsv" "$MAP"; do
  [[ -f "$f" ]] || { echo "ERROR: not found: $f (run the owner split and the collation for $RUN first)" >&2; exit 1; }
done
# GNU awk keeps one output pipe per Lab/Team open; ALLOW_ANY_AWK=1 only for small tests
if [[ -z "${ALLOW_ANY_AWK:-}" ]] && ! awk --version 2> /dev/null | grep -q 'GNU Awk'; then
  echo "ERROR: needs GNU awk" >&2; exit 1; fi
rm -rf "$WORK" && mkdir -p "$WORK/pieces" "$WORK/counts" || exit 1

# The folder of every scanned unit: target, group, unit, unit folder (as in the estimator's step 2;
# the volume folder is the first column of the target's target.txt)
find "$RUN_DIR" -name 'scan_*.tsv.gz' ! -name '._*' -not -path '*/recall_check/*' -not -path '*_sudo_work/*' -not -path '*/resume/*' | sort \
  | while IFS= read -r S; do
      REL="${S#$RUN_DIR/}"; IFS=/ read -r -a P <<< "$(dirname "$REL")"
      T="${P[0]}"; TROOT="$(cut -f1 "$RUN_DIR/$T/target.txt")"
      if [[ "${P[1]}" == _other ]]; then printf '%s\t.\t_other\t%s\n' "$T" "$TROOT"
      elif [[ "${P[1]}" == people ]]; then printf '%s\t.\t%s\t%s\n' "$T" "${P[2]}" "$TROOT/${P[2]}"
      elif [[ "${P[1]}" == by_group ]]; then printf '%s\t%s\t%s\t%s\n' "$T" "${P[2]}" "${P[4]}" "$TROOT/${P[2]}/${P[4]}"
      fi
    done > "$WORK/units.tsv"

# Routes: owner, unit folder, Lab/Team folder name. Owners known only by a number are
# "Unknown (ID n)" in the collation; the owner split names them by the number.
LC_ALL=C awk -F'\t' -v OFS='\t' '
  NR == FNR { root[$1 FS $2 FS $3] = $4; next }
  FNR == 1 { next }
  # Tables from the lab step before 29 Nov end each line in a carriage return: drop it
  { sub(/\r$/, ""); o = $1; if (o ~ /^Unknown \(ID [0-9]+\)$/) { o = $1; gsub(/[^0-9]/, "", o) }
    r = root[$2 FS $3 FS $4]; if (r == "") next
    d = tolower($5); gsub(/[^a-z0-9]+/, "_", d); gsub(/^_+|_+$/, "", d)
    print o, r, d, $5 }' "$WORK/units.tsv" "$MAP" > "$WORK/routes.tsv"
cut -f3,4 "$WORK/routes.tsv" | sort -u > "$WORK/lab_names.tsv"
echo "$(date '+%H:%M') $(wc -l < "$WORK/units.tsv") scanned folders, $(cut -f1 "$WORK/routes.tsv" | sort -u | wc -l) owners routed to $(wc -l < "$WORK/lab_names.tsv") Labs/Teams"

# The header every split file starts with
FIRST="$(LC_ALL=C awk -F'\t' 'NR == 2 { print $2; exit }' "$BY_OWNER/owners.tsv")"
gzip -dc "$BY_OWNER/$FIRST" | head -1 | gzip > "$WORK/header.gz"

# Step 1: every owner file -> one piece per Lab/Team (deepest matching unit folder; files under
# no unit folder go to the owner's most frequent Lab/Team, or Orphaned if the owner has no routes)
piece() {
  local O="$1" F="$2" SAFE
  set -o pipefail
  SAFE="$(echo "$O" | sed 's/[^A-Za-z0-9._-]/_/g')"
  gzip -dc "$BY_OWNER/$F" | LC_ALL=C awk -F'\t' -v o="$O" -v safe="$SAFE" -v w="$WORK" -v routes="$WORK/routes.tsv" '
    BEGIN {
      key = o; if (key ~ /^Unknown \(ID [0-9]+\)$/) gsub(/[^0-9]/, "", key)
      while ((getline line < routes) > 0) { split(line, a, "\t"); if (a[1] != key) continue
        r[a[2]] = a[3]; c[a[3]]++; k++ }
      def = "orphaned_no_group_leader"; m = 0
      for (d in c) if (c[d] > m) { m = c[d]; def = d }
      single = (length(c) <= 1)
    }
    NR == 1 { next }
    { if (single) d = def
      else { n = split($7, a, "/"); p = ""; d = ""
             for (i = 2; i < n && i <= 6; i++) { p = p "/" a[i]; if (p in r) d = r[p] }
             if (d == "") d = def }
      if (!(d in cmd)) { system("mkdir -p \"" w "/pieces/" d "\""); cmd[d] = "gzip > \"" w "/pieces/" d "/" safe ".tsv.gz\"" }
      print | cmd[d]; nf[d]++; nb[d] += $1 }
    END { for (d in nf) printf "%s\t%d\t%.0f\n", d, nf[d], nb[d] > (w "/counts/" safe ".tsv") }' \
    || { echo "ERROR: could not split owner $O" >&2; return 1; }
}
export -f piece; export WORK BY_OWNER
LC_ALL=C awk -F'\t' 'NR > 1 { print $1 "\t" $2 }' "$BY_OWNER/owners.tsv" | tr '\n' '\0' \
  | xargs -0 -r -n 1 -P "$THREADS" bash -c 'IFS=$'"'"'\t'"'"' read -r o f <<< "$0"; piece "$o" "$f"' \
  || { echo "ERROR: some owners could not be split (see above); nothing was replaced" >&2; exit 1; }

# Files and bytes per Lab/Team, with its name
cat "$WORK"/counts/*.tsv | LC_ALL=C awk -F'\t' -v OFS='\t' '
  NR == FNR { name[$1] = $2; next }
  { n[$1] += $2; b[$1] += $3 }
  END { for (d in n) printf "%s\t%s.tsv.gz\t%d\t%.0f\n", (d in name ? name[d] : "Orphaned (no group leader)"), d, n[d], b[d] }' \
  "$WORK/lab_names.tsv" - | sort -t$'\t' -k4,4nr > "$WORK/labs.body"
[[ -s "$WORK/labs.body" ]] || { echo "ERROR: no files were split; nothing was replaced" >&2; exit 1; }
echo "$(date '+%H:%M') split into $(wc -l < "$WORK/labs.body") Labs/Teams; joining their pieces"

# Step 2: per Lab/Team, header + pieces -> <lab>.tsv.gz
mkdir -p "$WORK/out" || exit 1
join_lab() { local d="$1"; cat "$WORK/header.gz" "$WORK/pieces/$d"/*.tsv.gz > "$WORK/out/$d.tsv.gz"; }
export -f join_lab
cut -f2 "$WORK/labs.body" | sed 's/\.tsv\.gz$//' | tr '\n' '\0' | xargs -0 -r -n 1 -P "$THREADS" bash -c 'join_lab "$0"' \
  || { echo "ERROR: joining failed; nothing was replaced" >&2; exit 1; }
{ printf 'lab\tfile\tfiles\tbytes\n'; cat "$WORK/labs.body"; } > "$WORK/out/labs.tsv"

# Swap the new split in place of the old one, and remove the working pieces
rm -rf "$OUT.old"; [[ -d "$OUT" ]] && mv "$OUT" "$OUT.old"
mv "$WORK/out" "$OUT" && rm -rf "$WORK" "$OUT.old"
echo "$(date '+%H:%M') done: $(( $(wc -l < "$OUT/labs.tsv") - 1 )) Labs/Teams in $OUT"
