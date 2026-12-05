#!/bin/bash
# Frozen copy for weekly_nf (from scripts/owner_pages_v1/01_split_by_owner.sbatch); only how it finds the storage folder (STORAGE,
# set by Nextflow) and the scripts beside it changed; resume/ pieces and ._ files are left out, as in 04_analyse.
#SBATCH -J split_owner
#SBATCH --partition=rhel_short
#SBATCH --time=0-08:00
#SBATCH --cpus-per-task=8
#SBATCH --mem=8G
#SBATCH -o ../../data/scans/logs/split_owner_%j.log
#SBATCH --mail-type=END,FAIL
# Split one dated scan run by file owner: every file line of every scan in data/scans/<RUN>/
# goes into data/by_owner/<RUN>/<owner>.tsv.gz, in the same columns as a scan (size_bytes,
# alloc_blocks, mtime_epoch, inode, nlinks, owner, path), so the page builders read it as a scan.
# Reads only the scan files, never the scanned folders, so nothing can be recalled.
#
# Runs in parallel (one CPU per scan, then one per owner):
#   1. every scan, THREADS at once: its lines go into one compressed piece per owner,
#      work/pieces/<owner>/<scan>.tsv.gz, and a count of files and bytes per owner
#   2. every owner, THREADS at once: a header plus all their pieces joined into <owner>.tsv.gz
#      (joined gzip files are one valid gzip file, so nothing is compressed twice)
#
# The same share mounted twice (/oshlack_lab and /team_folders/oshlack_lab) is read once: a
# /team_folders/<x> scan is skipped when the run also has the top-level target <x>.
# The split is rebuilt from scratch each time (every owner file is replaced), so run it again
# after more scans finish.
#
# Usage, from this folder (scripts/owner_pages_v1), in sinteractive:
#   sbatch 01_split_by_owner.sbatch YYMMDD          (or: bash 01_split_by_owner.sbatch YYMMDD [THREADS])
# Output: data/by_owner/<RUN>/<owner>.tsv.gz and data/by_owner/<RUN>/owners.tsv
#   (owner, file name, files, bytes). Owner names that are not plain (e.g. a bare UID) are
#   written with anything other than letters, digits, . _ - replaced by _.

set -uo pipefail
umask 077

# Arguments and folders
if [[ $# -lt 1 || ! "$1" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "Usage: sbatch 01_split_by_owner.sbatch YYMMDD [THREADS]" >&2; exit 1; fi
RUN="$1"; THREADS="${2:-${SLURM_CPUS_PER_TASK:-4}}"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
RUN_DIR="$STORAGE/data/scans/$RUN"
OUT="$STORAGE/data/by_owner/$RUN"
WORK="$OUT.work"
if [[ ! -d "$RUN_DIR" ]]; then echo "ERROR: no run $RUN in $STORAGE/data/scans" >&2; exit 1; fi
# GNU awk keeps one output pipe per owner of a scan open; ALLOW_ANY_AWK=1 only for small tests
if [[ -z "${ALLOW_ANY_AWK:-}" ]] && ! awk --version 2> /dev/null | grep -q 'GNU Awk'; then
  echo "ERROR: needs GNU awk" >&2; exit 1; fi
rm -rf "$WORK" && mkdir -p "$WORK/pieces" "$WORK/counts" || exit 1

# The scans to read: all finished ones, minus /team_folders/<x> when <x> is also a target
TARGETS="$(for D in "$RUN_DIR"/*/; do basename "$D"; done)"
find "$RUN_DIR" -name 'scan_*.tsv.gz' ! -name '._*' -not -path '*/recall_check/*' -not -path '*_sudo_work/*' -not -path '*/resume/*' | sort > "$WORK/scans.all"
: > "$WORK/scans.use"; : > "$WORK/scans.skipped"
while IFS= read -r S; do
  REL="${S#$RUN_DIR/}"
  if [[ "$REL" == team_folders/people/* ]]; then
    U="$(echo "$REL" | cut -d/ -f3)"
    if grep -qx "$U" <<< "$TARGETS"; then echo "$S" >> "$WORK/scans.skipped"; continue; fi
  fi
  echo "$S" >> "$WORK/scans.use"
done < "$WORK/scans.all"
if [[ ! -s "$WORK/scans.use" ]]; then echo "ERROR: no finished scans in $RUN_DIR" >&2; exit 1; fi
echo "$(date '+%H:%M') $(wc -l < "$WORK/scans.use") scans to split with $THREADS at once, $(wc -l < "$WORK/scans.skipped") skipped as duplicate mounts"

# The header every owner file starts with (all scans share it)
gzip -dc "$(head -1 "$WORK/scans.use")" | head -1 | gzip > "$WORK/header.gz"

# Step 1: one scan -> one compressed piece per owner, plus files and bytes per owner.
# Columns: 1 size, 2 alloc_blocks, 3 mtime, 4 inode, 5 nlinks, 6 owner, 7.. path
export RUN_DIR WORK
piece() {
  local S="$1" ID
  ID="$(dirname "${S#$RUN_DIR/}" | tr '/' '+')"
  gzip -dc "$S" | tail -n +2 | LC_ALL=C awk -F'\t' -v OFS='\t' -v w="$WORK" -v id="$ID" '
    NF < 7 { bad++; next }
    {
      o = $6; safe = o; gsub(/[^A-Za-z0-9._-]/, "_", safe); if (safe == "") safe = "_none_"
      if (!(safe in cmd)) {
        system("mkdir -p \"" w "/pieces/" safe "\"")
        cmd[safe] = "gzip > \"" w "/pieces/" safe "/" id ".tsv.gz\""; name[safe] = o
      }
      print | cmd[safe]
      n[safe]++; b[safe] += $1
    }
    END {
      for (s in cmd) close(cmd[s])
      for (s in n) printf "%s\t%s\t%d\t%.0f\n", s, name[s], n[s], b[s] > (w "/counts/" id ".tsv")
      if (bad) printf "%s: %d short lines left out\n", id, bad > "/dev/stderr"
    }' || { echo "ERROR: could not split $S" >&2; return 1; }
}
export -f piece
tr '\n' '\0' < "$WORK/scans.use" | xargs -0 -r -n 1 -P "$THREADS" bash -c 'piece "$0"' \
  || { echo "ERROR: some scans could not be split (see above); nothing was replaced" >&2; exit 1; }

# Files and bytes per owner over all scans
cat "$WORK"/counts/*.tsv | LC_ALL=C awk -F'\t' -v OFS='\t' '{ n[$1] += $3; b[$1] += $4; name[$1] = $2 }
  END { for (s in n) printf "%s\t%s.tsv.gz\t%d\t%.0f\n", name[s], s, n[s], b[s] }' \
  | sort -t$'\t' -k4,4nr > "$WORK/owners.body"
echo "$(date '+%H:%M') split into $(wc -l < "$WORK/owners.body") owners; joining their pieces"

# Step 2: per owner, header + pieces -> <owner>.tsv.gz (gzip members joined), THREADS at once
mkdir -p "$WORK/out" || exit 1
join_owner() { local s="$1"; cat "$WORK/header.gz" "$WORK/pieces/$s"/*.tsv.gz > "$WORK/out/$s.tsv.gz"; }
export -f join_owner
cut -f2 "$WORK/owners.body" | sed 's/\.tsv\.gz$//' \
  | tr '\n' '\0' | xargs -0 -r -n 1 -P "$THREADS" bash -c 'join_owner "$0"' \
  || { echo "ERROR: joining failed; nothing was replaced" >&2; exit 1; }
{ printf 'owner\tfile\tfiles\tbytes\n'; cat "$WORK/owners.body"; } > "$WORK/out/owners.tsv"
cp "$WORK/scans.skipped" "$WORK/out/skipped_duplicate_mounts.txt"

# Swap the new split in place of the old one, and remove the working pieces
rm -rf "$OUT.old"; [[ -d "$OUT" ]] && mv "$OUT" "$OUT.old"
mv "$WORK/out" "$OUT" && rm -rf "$WORK" "$OUT.old"
echo "$(date '+%H:%M') done: $(( $(wc -l < "$OUT/owners.tsv") - 1 )) owners in $OUT"
