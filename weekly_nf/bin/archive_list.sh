#!/bin/bash
# Frozen copy for weekly_nf (from scripts/fastq_v1/02_archive_list.sh): Nextflow runs it (STORAGE set);
# the hashing scripts (03c, 03d) are the pipeline's, in BUILDERS/scripts, with its rules; awk with LC_ALL=C.
# Usage: archive_list.sh RUN BUILDERS
# The archive-area FASTQ list of one run (cleanup rules 0.7.1): every FASTQ in the run's FASTQ database
# (01_fastq_db.sbatch) under an archive area listed in data/lists/archive_areas.txt (/pipeline/Archives,
# /pipeline/Runs, /dawson_mediaflux, /home/outsourced_fastq_runs). A raw FASTQ elsewhere with the same
# name and exact size counts as held in an archive area (rules G4, A1).
# Then the two hashed lists the page builders read, with no file names in them (../03c, ../03d).
#
# Usage, from this folder (scripts/fastq_v1), in sinteractive with R loaded (`mamba activate r_env`):
#   bash 02_archive_list.sh RUN          (after 01_fastq_db.sbatch RUN has finished)
# Output, in data/repository/ (readable only by you):
#   repo_fastqs_archive_<RUN>.tsv.gz          readable list: name, size_bytes, alloc_blocks, mtime_epoch, path
#   repo_fastqs_hashed_archive_<RUN>.tsv.gz   hashed keys of name + size (03c)
#   repo_samples_hashed_archive_<RUN>.tsv.gz  hashed samples (03d)
# owner_pages_v2 uses the hashed list of its run automatically. Reads only the FASTQ database.

set -uo pipefail
umask 077
if [[ $# -ne 2 || ! "$1" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "Usage: archive_list.sh RUN BUILDERS" >&2; exit 1; fi
RUN="$1"; BUILDERS="$2"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
[[ -f "$BUILDERS/scripts/03c_hash_repository_list.R" && -f "$BUILDERS/rules/cleanup_rules.yaml" ]] || { echo "ERROR: no hashing scripts or rules in $BUILDERS" >&2; exit 1; }
DB="$STORAGE/data/fastq/$RUN/fastq_files.tsv.gz"
AREAS="$STORAGE/data/lists/archive_areas.txt"
OUT_DIR="$STORAGE/data/repository"
LIST="$OUT_DIR/repo_fastqs_archive_$RUN.tsv.gz"
for f in "$DB" "$AREAS"; do [[ -f "$f" ]] || { echo "ERROR: not found: $f" >&2; exit 1; }; done
command -v Rscript > /dev/null || { echo "ERROR: load R first (mamba activate r_env)" >&2; exit 1; }
# The output folder (exists in the storage folder; made here for a new or test storage folder)
mkdir -p "$OUT_DIR" || exit 1

# The FASTQ under an archive area, in the columns of the repository list (03a). The database has no
# allocated blocks, which the hashing doesn't use, so that column is left empty. Counted per area.
gzip -dc "$DB" | LC_ALL=C awk -F'\t' -v OFS='\t' -v areas="$AREAS" '
  BEGIN { while ((getline a < areas) > 0) if (a != "" && a !~ /^#/) { n++; A[n] = a }
          print "name", "size_bytes", "alloc_blocks", "mtime_epoch", "path" }
  NR == 1 { next }
  { p = $10; for (i = 11; i <= NF; i++) p = p "\t" $i
    for (i = 1; i <= n; i++) if (index(p, A[i]) == 1) { print $9, $5, "", $6, p; c[i]++; b[i] += $5; break } }
  END { for (i = 1; i <= n; i++) printf "  %-32s %10d FASTQ %9.1f TB\n", A[i], c[i] + 0, (b[i] + 0) / 1e12 > "/dev/stderr" }' \
  | gzip > "$LIST.tmp" && mv -f "$LIST.tmp" "$LIST" || { echo "ERROR: could not make $LIST" >&2; exit 1; }
N=$(( $(gzip -dc "$LIST" | wc -l) - 1 ))
# None in a test run (its targets hold no archive area): no list, so the pages use the 3 Nov list as
# before; none in a real run is an error
if [[ "$N" -eq 0 && "$RUN" == *_* ]]; then rm -f "$LIST"; echo "Test run $RUN: no FASTQ under an archive area, no archive list (the pages use the 3 Nov list)"; exit 0; fi
[[ "$N" -gt 0 ]] || { echo "ERROR: no FASTQ under any archive area in $DB" >&2; exit 1; }
echo "$N archive-area FASTQ in $LIST"

# The hashed lists the page builders read (same scripts as for the 3 Nov repository list)
cd "$BUILDERS/scripts" || exit 1
Rscript 03c_hash_repository_list.R "$LIST" "$OUT_DIR/repo_fastqs_hashed_archive_$RUN.tsv.gz" || exit 1
Rscript 03d_hash_repository_samples.R "$LIST" || exit 1
ls -l "$OUT_DIR"/repo_*archive_"$RUN".tsv.gz
