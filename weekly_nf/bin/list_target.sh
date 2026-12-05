#!/bin/bash
# List one scan target into the run's folder, and write the jobs for Nextflow.
# The listing part of 01_scan_jobs.sh scan (full_scan_v1), unchanged, without the sbatch part:
# Nextflow runs one scan_unit.sh task per folder and one 01c_scan_other.sh task per target instead.
#
# Usage (Nextflow runs it; STORAGE must be set):
#   list_target.sh RUN LABEL FOLDER DEPTH EXCLUDE METHOD SPLIT
#     EXCLUDE  comma-separated group or unit folder names to leave out ("-" for none)
#     METHOD   find (folders you can read) or sudo (each folder scanned with sudo ls)
#     SPLIT    comma-separated folders of a depth-1 target to scan one level deeper ("-" for none):
#              each becomes a group of its own (by_group/<name>), each folder in it one scan task, and
#              files lying directly in it go to the other job. For a folder too big for one task
#              (/pathology/NGS: 81 M files, 19 h in run 261129). Added for weekly_nf.
# Writes, in data/scans/RUN/LABEL/ (as 01_scan_jobs.sh did): target.txt, groups.list, groups/<g>.list,
# not_scanned.tsv, other.list0, and each group's folder.txt. In the task folder: units.tsv
# (label, group, unit, group folder below STORAGE, folder scanned, sudo 0/1).
#
# Only directory listings and tests on the entries themselves: nothing is opened, so nothing
# can be recalled. Links are never followed.

set -uo pipefail
umask 077
shopt -s nullglob dotglob   # dotglob: the depth-1 job list is groups/..list

# Arguments, and the storage project folder from the environment (set by Nextflow)
if [[ $# -ne 7 ]]; then echo "Usage: list_target.sh RUN LABEL FOLDER DEPTH EXCLUDE METHOD SPLIT" >&2; exit 1; fi
RUN="$1"; L="$2"; ROOT="${3%/}"; DEPTH="$4"; EXCL="$5"; METHOD="$6"; SPLIT="${7// /}"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
[[ "$EXCL" == - ]] && EXCL=""
[[ "$SPLIT" == - ]] && SPLIT=""
if [[ -n "$SPLIT" && "$DEPTH" != 1 ]]; then echo "ERROR: $L: split_deeper is only for depth-1 targets" >&2; exit 1; fi
if [[ ! "$RUN" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "ERROR: RUN must be YYMMDD or YYMMDD_name, got: $RUN" >&2; exit 1; fi
if [[ ! "$L" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ || "$ROOT" != /* || ! "$DEPTH" =~ ^[12]$ ]]; then
  echo "ERROR: bad target: $L / $ROOT / $DEPTH (label, full path, depth 1 or 2)" >&2; exit 1
fi
case "$METHOD" in find) SCAN_SUDO=0 ;; sudo) SCAN_SUDO=1 ;; *) echo "ERROR: method must be find or sudo here, got: $METHOD" >&2; exit 1 ;; esac
RUN_REL="data/scans/$RUN"; TREL="$RUN_REL/$L"; TDIR="$STORAGE/$TREL"

# A plain name: nothing that could point somewhere else, and safe as a list line
plain() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

# Folders left out on request (the exclude column): a name matches a group or a unit folder
excluded() { local x=",$EXCL,"; x="${x// /}"; [[ "$x" == *",$1,"* ]]; }

# Folders scanned one level deeper (the split_deeper column): a unit name of a depth-1 target
deeper() { [[ ",$SPLIT," == *",$1,"* ]]; }

# The target's folder must exist, be a real folder and be listable by you
if [[ -L "$ROOT" ]]; then echo "ERROR: $L: $ROOT is a link; give the real folder" >&2; exit 1; fi
if [[ ! -d "$ROOT" ]]; then echo "ERROR: $L: folder not found: $ROOT" >&2; exit 1; fi
if [[ ! -r "$ROOT" || ! -x "$ROOT" ]]; then echo "ERROR: $L: no read access to $ROOT (use method sudo_whole)" >&2; exit 1; fi

# List the target into folder $1 (enumerate() of 01_scan_jobs.sh): groups.list, groups/<group>.list,
# not_scanned.tsv (path, reason), other.list0 (odd-named folders, scanned whole by the other job)
enumerate() {
  local W="$1" P N G
  mkdir -p "$W/groups"
  printf 'path\treason\n' > "$W/not_scanned.tsv"; : > "$W/groups.list"; : > "$W/other.list0"

  # Sort one entry of a listed folder. Arguments: entry path, file to add plain folders to.
  sort_entry() {
    local P="$1" OUT="$2" N; N="$(basename "$P")"
    case "$N" in .snapshot|.snapshots|'~snapshot'|.zfs) return ;; esac   # snapshot copies, never scanned
    if excluded "$N"; then printf '%s\tleft out on request (exclude column of the targets list)\n' "$P" >> "$W/not_scanned.tsv"; return; fi
    if [[ -L "$P" ]]; then printf '%s\tlink, not followed\n' "$P" >> "$W/not_scanned.tsv"
    elif [[ ! -d "$P" ]]; then return   # files are picked up by the other job
    # Unreadable: not scanned, except in sudo mode where the job reads it as root. A group folder must
    # always be readable, since its contents are listed here, as you.
    elif [[ ( ! -r "$P" || ! -x "$P" ) && ( "$SCAN_SUDO" != 1 || "$OUT" == "$W/groups.list" ) ]]; then printf '%s\tno read access\n' "$P" >> "$W/not_scanned.tsv"
    elif plain "$N"; then printf '%s\n' "$N" >> "$OUT"
    else printf '%s\0' "$P" >> "$W/other.list0"; printf '%s\tname not plain: scanned whole by the other job\n' "$P" >> "$W/not_scanned.tsv"; fi
  }

  # Groups: the target itself (depth 1), or the folders directly inside it (depth 2). A depth-1
  # target's split_deeper folders are groups too; each must be a plain, real folder you can list
  # (its contents are listed here, as you), else the listing stops.
  if [[ "$DEPTH" == 1 ]]; then
    echo . > "$W/groups.list"
    for N in ${SPLIT//,/ }; do
      P="$ROOT/$N"
      if ! plain "$N" || [[ -L "$P" || ! -d "$P" || ! -r "$P" || ! -x "$P" ]]; then
        echo "ERROR: $L: split_deeper folder $P is not a plain, real folder you can list" >&2; exit 1
      fi
      if excluded "$N"; then echo "ERROR: $L: $N is both left out and split deeper" >&2; exit 1; fi
      echo "$N" >> "$W/groups.list"
    done
  else
    while IFS= read -r -d '' P; do sort_entry "$P" "$W/groups.list"; done \
      < <(LC_ALL=C find "$ROOT" -mindepth 1 -maxdepth 1 -print0 | LC_ALL=C sort -z)
  fi

  # Units in each group. No read access to a unit is recorded by the scan job itself (state no_access).
  while IFS= read -r G; do
    local GP="$ROOT"; [[ "$G" != . ]] && GP="$ROOT/$G"
    : > "$W/groups/$G.list.tmp"
    while IFS= read -r -d '' P; do
      N="$(basename "$P")"
      # A folder split deeper is its own group, not a unit of the target
      if [[ "$G" == . ]] && deeper "$N"; then continue; fi
      if excluded "$N"; then sort_entry "$P" "$W/groups/$G.list.tmp"
      elif plain "$N" && [[ -d "$P" && ! -L "$P" ]]; then printf '%s\n' "$N" >> "$W/groups/$G.list.tmp"
      else sort_entry "$P" "$W/groups/$G.list.tmp"; fi
    done < <(LC_ALL=C find "$GP" -mindepth 1 -maxdepth 1 -print0 | LC_ALL=C sort -z)
    LC_ALL=C sort -u "$W/groups/$G.list.tmp" > "$W/groups/$G.list"; rm -f "$W/groups/$G.list.tmp"
  done < "$W/groups.list"
}

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
enumerate "$W"

# A target's folder belongs to one folder and depth for the whole run
mkdir -p "$TDIR" || exit 1
printf '%s\t%s\n' "$ROOT" "$DEPTH" > "$W/target.txt"
if [[ -f "$TDIR/target.txt" ]] && ! cmp -s "$W/target.txt" "$TDIR/target.txt"; then
  echo "ERROR: $TDIR was made for $(cat "$TDIR/target.txt"), not $ROOT depth $DEPTH" >&2; exit 1
fi

# The lists are fixed once made, so a run that is resumed scans the same folders. A list that changed
# (a folder added or removed since) stops here: finish the run, or start a new RUN.
for f in groups.list $(sed 's|.*|groups/&.list|' "$W/groups.list"); do
  if [[ -f "$TDIR/$f" ]] && ! cmp -s "$W/$f" "$TDIR/$f"; then
    echo "ERROR: $L: $f has changed since this run's lists were made; start a new RUN or move $TDIR away" >&2; exit 1
  fi
done
cp "$W/target.txt" "$W/groups.list" "$W/not_scanned.tsv" "$W/other.list0" "$TDIR/"
mkdir -p "$TDIR/groups" && find "$W/groups" -name '*.list' -exec cp {} "$TDIR/groups/" \;
mkdir -p "$TDIR/_other/logs"

# One line per folder to scan, for Nextflow: label, group, unit, group folder (below STORAGE),
# the folder to scan, and whether to scan it with sudo ls
: > units.tsv
while IFS= read -r G; do
  if [[ "$G" == . ]]; then GREL="$TREL"; GROOT="$ROOT"; else GREL="$TREL/by_group/$G"; GROOT="$ROOT/$G"; fi
  mkdir -p "$STORAGE/$GREL/people" || exit 1
  printf '%s\n' "$GROOT" > "$STORAGE/$GREL/folder.txt"
  while IFS= read -r U; do
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$L" "$G" "$U" "$GREL" "$GROOT/$U" "$SCAN_SUDO" >> units.tsv
  done < "$TDIR/groups/$G.list"
done < "$TDIR/groups.list"
echo "$L: $(wc -l < units.tsv | tr -d ' ') folder(s) to scan in $(wc -l < "$TDIR/groups.list" | tr -d ' ') group(s)"
