#!/bin/bash
# Scan one folder (a person, project or team) of a scan target. The per-folder job of the full scan
# (01a_scan_one_folder.sbatch, full_scan_v1), unchanged, except that Nextflow gives the folder as
# arguments instead of an array task number and a list line.
#
# Usage (Nextflow runs it; STORAGE must be set):
#   scan_unit.sh GROUP_REL UNIT FOLDER SUDO
#     GROUP_REL  the group's folder below STORAGE, e.g. data/scans/261206/home
#     UNIT       the folder's name (results go to GROUP_REL/people/UNIT/)
#     FOLDER     the folder to scan, e.g. /home/jsmith
#     SUDO       1 = scan with sudo ls (your sudo rule, no password), 0 = find
# Results: scan_<date>.tsv.gz, scan_<date>.errors.log and status.tsv in GROUP_REL/people/UNIT/.
# Safe to run again: a finished scan is kept, a scan that stopped early starts over.
#
# Metadata only: find -printf or sudo ls read folder listings and file details. No file is opened,
# so nothing is recalled from the archive, and nothing is changed.

set -uo pipefail
umask 077

# Arguments, the storage project folder (from Nextflow) and the scripts beside this one
if [[ $# -ne 4 ]]; then echo "Usage: scan_unit.sh GROUP_REL UNIT FOLDER SUDO" >&2; exit 1; fi
GREL="$1"; NAME="$2"; DIR="${3%/}"; SCAN_SUDO="$4"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
BIN="$(cd "$(dirname "$0")" && pwd)"

# Only a plain folder name: nothing that could point somewhere else
if [[ ! "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then echo "ERROR: refusing a folder name that is not plain: $NAME" >&2; exit 1; fi
if [[ "$GREL" != data/scans/* || "$DIR" != /* ]]; then echo "ERROR: unexpected group $GREL or folder $DIR" >&2; exit 1; fi
PERSON="$STORAGE/$GREL/people/$NAME"
mkdir -p "$PERSON" || exit 1
STARTED="$(date '+%Y-%m-%d %H:%M')"

# One line of status, replaced in one step so it is never half written (same columns as 01a)
status() {  # state files problems scan note
  printf 'name\tstate\tfiles\tproblems\tscan\tjob\tstarted\tfinished\tnote\n%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$NAME" "$1" "$2" "$3" "$4" "${SLURM_JOB_ID:-}" "$STARTED" "$(date '+%Y-%m-%d %H:%M')" "$5" > "$PERSON/status.tsv.tmp"
  mv -f "$PERSON/status.tsv.tmp" "$PERSON/status.tsv"
}

# A finished scan is kept: nothing to do
if compgen -G "$PERSON/scan_*.tsv.gz" > /dev/null; then echo "$NAME: already scanned, skipping"; exit 0; fi

# Never two scans of one folder at once. A lock left by a job that has ended is taken over.
LOCK="$PERSON/.lock"
if ! mkdir "$LOCK" 2> /dev/null; then
  HOLDER="$(cat "$LOCK/job" 2> /dev/null)"
  if [[ -n "$HOLDER" ]] && squeue -h -j "$HOLDER" 2> /dev/null | grep -q .; then
    echo "$NAME: job $HOLDER is already scanning this folder, skipping"; exit 0
  fi
  echo "$NAME: taking over a lock left by job ${HOLDER:-unknown}, which has ended"
fi
echo "${SLURM_JOB_ID:-}" > "$LOCK/job"
trap 'rm -f "$LOCK/job"; rmdir "$LOCK" 2> /dev/null' EXIT

# The folder must exist, be a real folder rather than a link elsewhere, and be readable
if [[ -L "$DIR" ]]; then status link_refused 0 0 "" "$DIR is a link"; echo "$NAME: $DIR is a link, not scanned"; exit 0; fi
if [[ ! -d "$DIR" ]]; then status no_folder 0 0 "" "$DIR not found"; echo "$NAME: $DIR not found"; exit 0; fi
# In sudo mode the folder is checked and scanned as root with sudo stat and sudo ls, so it need not be
# readable by you. The folder holding this project is read with find (you can read it; ls can't leave
# the project out).
SCAN_OPT=()
if [[ "$SCAN_SUDO" == 1 && "$STORAGE/" == "$DIR/"* ]]; then
  echo "$NAME: holds this project's folder, scanned with find (you can read it)"
elif [[ "$SCAN_SUDO" == 1 ]]; then
  if [[ "$(sudo -n /usr/bin/stat -c %F -- "$DIR" 2> /dev/null)" != directory ]]; then
    status no_access 0 0 "" "sudo stat could not check $DIR"; echo "$NAME: sudo stat could not check $DIR"; exit 0
  fi
  SCAN_OPT=(-s)
elif [[ ! -r "$DIR" || ! -x "$DIR" ]]; then
  status no_access 0 0 "" "no read access to $DIR"; echo "$NAME: no read access to $DIR"; exit 0
fi

# Scan. A scan that stopped early left only a .partial file, which is replaced.
rm -f "$PERSON"/scan_*.tsv.partial
status running 0 0 "" ""
echo "$NAME: scanning $DIR"
bash "$BIN/01b_find_scan.sh" -o "$PERSON" ${SCAN_OPT[@]+"${SCAN_OPT[@]}"} "$DIR"
RC=$?
SCAN="$(ls -t "$PERSON"/scan_*.tsv.gz 2> /dev/null | head -1)"
if [[ $RC -ne 0 || -z "$SCAN" ]]; then status failed 0 0 "" "scan script exited with $RC"; echo "ERROR: $NAME: scan failed" >&2; exit 1; fi

# Record what the scan found. Problems are usually folders that couldn't be read.
FILES=$(( $(gzip -dc "$SCAN" | wc -l) - 1 ))
ERRORS="${SCAN%.tsv.gz}.errors.log"
PROBLEMS=$(wc -l < "$ERRORS" | tr -d ' ')
if [[ "$PROBLEMS" -gt 0 ]]; then STATE=done_with_problems; elif [[ "$FILES" -eq 0 ]]; then STATE=empty; else STATE=done; fi
status "$STATE" "$FILES" "$PROBLEMS" "$(basename "$SCAN")" ""
echo "$NAME: $STATE, $FILES files, $PROBLEMS problem line(s)"
