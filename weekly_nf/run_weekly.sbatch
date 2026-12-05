#!/bin/bash
#SBATCH -J weekly_nf
#SBATCH --partition=rhel_long
#SBATCH --time=3-00:00:00
#SBATCH --cpus-per-task=2
#SBATCH --mem=8G
#SBATCH -o ../../data/scans/logs/weekly_nf_%j.log
#SBATCH --mail-type=END,FAIL

# The weekly storage scan, in one command: runs the Nextflow pipeline (main.nf), which submits every
# scan, analysis and page step as its own Slurm job, and waits for them. Two stages, each its own job
# with its own 3 days (run 261129 ran out of time in the pages):
#   scan    scans, tables, Labs/Teams, weekly tally and trend report, the splits by owner and Lab/Team
#   pages   every owner's and Lab/Team's pages with their index
# This job runs the scan stage and, when it has finished without error, submits the pages stage as a
# job of its own (the same command with STAGE=pages).
#
# Usage, from this folder (toolkit/weekly_nf), in sinteractive with r_env active (the jobs inherit it):
#   sbatch run_weekly.sbatch              run named after today (YYMMDD)
#   sbatch run_weekly.sbatch 261206       a named run; the same name again resumes it
#   sbatch run_weekly.sbatch 261206_test TARGETS=../../data/lists/weekly_targets_test.tsv
# Settings after the run name (all optional):
#   TARGETS=file   targets list (default ../../data/lists/weekly_targets.tsv)
#   PEOPLE=file    AD snapshot (default: the newest data/people/<RUN>/people.tsv)
#   PEOPLE_DB=file people database for the Lab/Team of each removal workbook (default
#                  data/people_db/people.tsv; build it on the cluster with scripts/people_db/people_db.py)
#   PYTHON=python  Python with openpyxl for the removal workbooks (default: python3 on the PATH; if
#                  another python3 comes first, e.g. ColabFold's, give r_env's by its full path)
#   STAGE=pages    only the pages stage (the scan stage of this run must have finished)
#   STAGE=scan     only the scan stage (the pages stage is not submitted after it)
#   THROTTLE=n     folder scans at once (default: throttle in nextflow.config)
#   LONG_THROTTLE=n  scans of the known slow folders (long_folders) at once, on top of THROTTLE
#   STUB=1         dry run: every step only says what it would do; nothing is scanned or written
#                  outside data/nf_work (runs both stages on this node, no Slurm jobs)
# A run that stopped (time limit, node failure, a fix in between) carries on where it was when the same
# command is given again: finished scans are kept and Nextflow resumes the rest.
#
# Never recalls anything: every scan reads folder listings and file details only.

set -uo pipefail
umask 077

# Where everything is: this folder holds main.nf; the storage project is two levels up
cd "${SLURM_SUBMIT_DIR:-$PWD}" || exit 1
if [[ ! -f main.nf || ! -f nextflow.config ]]; then echo "ERROR: submit this from the weekly_nf folder" >&2; exit 1; fi
PIPE="$PWD"
STORAGE="$(cd ../.. && pwd)"

# The run name (default today) and the optional settings after it
RUN="${1:-$(date +%y%m%d)}"; [[ $# -gt 0 ]] && shift
if [[ ! "$RUN" =~ ^[0-9]{6}(_[A-Za-z0-9]+)?$ ]]; then echo "ERROR: run must be YYMMDD or YYMMDD_name, got: $RUN" >&2; exit 1; fi
TARGETS="$STORAGE/data/lists/weekly_targets.tsv"; PEOPLE=""; STUB=0; STAGE=""
PEOPLE_DB="$STORAGE/data/people_db/people.tsv"; PYTHON=""; LIMITS=()
for A in "$@"; do
  case "$A" in
    TARGETS=*) TARGETS="$(cd "$(dirname "${A#TARGETS=}")" && pwd)/$(basename "${A#TARGETS=}")" ;;
    PEOPLE=*) PEOPLE="$(cd "$(dirname "${A#PEOPLE=}")" && pwd)/$(basename "${A#PEOPLE=}")" ;;
    STUB=1) STUB=1 ;;
    STAGE=scan|STAGE=pages) STAGE="${A#STAGE=}" ;;
    PEOPLE_DB=*) PEOPLE_DB="$(cd "$(dirname "${A#PEOPLE_DB=}")" && pwd)/$(basename "${A#PEOPLE_DB=}")" ;;
    PYTHON=*) PYTHON="${A#PYTHON=}" ;;
    # scan limits: a whole number of 1 or more, handed to Nextflow as --throttle / --long_throttle
    THROTTLE=*|LONG_THROTTLE=*)
      [[ "${A#*=}" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: $A: needs a whole number of 1 or more" >&2; exit 1; }
      K="${A%%=*}"; LIMITS+=(--"$(tr 'A-Z' 'a-z' <<< "$K")" "${A#*=}") ;;
    *) echo "ERROR: unknown setting: $A (TARGETS=, PEOPLE=, PEOPLE_DB=, PYTHON=, THROTTLE=, LONG_THROTTLE=, STAGE=scan|pages or STUB=1)" >&2; exit 1 ;;
  esac
done

# The AD snapshot: the newest one unless given. It needs your Windows password to make, so the pipeline
# never makes one; refresh it now and then with scripts/users/map_users_to_leaders.py.
if [[ -z "$PEOPLE" ]]; then
  PEOPLE="$(ls -d "$STORAGE"/data/people/*/people.tsv 2> /dev/null | sort | tail -1)"
fi
for f in "$TARGETS" "$PEOPLE" "$PEOPLE_DB"; do [[ -n "$f" && -f "$f" ]] || { echo "ERROR: not found: ${f:-AD snapshot (data/people/<RUN>/people.tsv)}" >&2; exit 1; }; done

# Everything the steps need, checked before anything starts: Nextflow, R with its packages and pandoc
# (for the report), Python, and sudo for ls and stat (the locked folders). No fallbacks: a missing piece
# stops here with what to do.
if ! command -v module > /dev/null 2>&1 && [[ -f /etc/profile.d/modules.sh ]]; then source /etc/profile.d/modules.sh; fi
module load nextflow 2> /dev/null || { echo "ERROR: module load nextflow failed" >&2; exit 1; }
command -v nextflow > /dev/null || { echo "ERROR: nextflow not found after module load nextflow" >&2; exit 1; }
command -v Rscript > /dev/null || { echo "ERROR: Rscript not found: activate r_env, then submit again" >&2; exit 1; }
command -v python3 > /dev/null || { echo "ERROR: python3 not found: activate r_env, then submit again" >&2; exit 1; }
# The workbooks' Python (full path, so the jobs use the same one), with openpyxl
PYTHON="$(command -v "${PYTHON:-python3}")" || { echo "ERROR: PYTHON not found: ${PYTHON:-python3}" >&2; exit 1; }
"$PYTHON" -c 'import openpyxl' 2> /dev/null \
  || { echo "ERROR: $PYTHON has no openpyxl (the removal workbooks need it): give PYTHON=<r_env's python3, full path>" >&2; exit 1; }
# The splits keep one output pipe per owner open, which needs GNU awk (as the full scan's splits did)
awk --version 2> /dev/null | grep -q 'GNU Awk' || { echo "ERROR: the splits need GNU awk (awk --version)" >&2; exit 1; }
Rscript -e 'for (p in c("data.table", "ggplot2", "knitr", "rmarkdown", "yaml", "dplyr", "readr", "DT", "htmltools")) if (!requireNamespace(p, quietly = TRUE)) stop("R package missing: ", p);
            if (!rmarkdown::pandoc_available()) stop("pandoc not found (needed for the report)")' || exit 1
if [[ $STUB -eq 0 ]]; then
  sudo -n -l /usr/bin/ls > /dev/null 2>&1 && sudo -n -l /usr/bin/stat > /dev/null 2>&1 \
    || { echo "ERROR: sudo may not run ls and stat without a password here (sudo -l)" >&2; exit 1; }
fi

# Nextflow's working folders: one launch folder per stage, so the same command resumes that stage
# (-resume picks up the last session of its launch folder); one work folder; logs per run and stage
NFW="$STORAGE/data/nf_work"; LOGS="$NFW/logs/$RUN"
mkdir -p "$NFW/work" "$NFW/scan" "$NFW/pages" "$LOGS" || exit 1
echo "Run $RUN on $(hostname), $(date '+%Y-%m-%d %H:%M')"
echo "  pipeline: $PIPE ($(git -C "$PIPE" rev-parse --short HEAD 2> /dev/null || echo 'not in git'))"
echo "  targets:  $TARGETS"
echo "  people:   $PEOPLE"
echo "  people database: $PEOPLE_DB"
echo "  python:   $PYTHON"
[[ $STUB -eq 1 ]] && echo "  STUB: dry run, nothing is scanned"

# Run one stage of the pipeline from its launch folder: on Slurm for real, on this node for a stub run
PROFILE=slurm; EXTRA=()
if [[ $STUB -eq 1 ]]; then PROFILE=local; EXTRA=(-stub-run); fi
run_stage() {  # stage
  echo "Stage $1: $(date '+%Y-%m-%d %H:%M')"
  ( cd "$NFW/$1" && nextflow -log "$LOGS/nextflow_$1.log" run "$PIPE/main.nf" -profile "$PROFILE" -w "$NFW/work" -resume ${EXTRA[@]+"${EXTRA[@]}"} \
      -with-report "$LOGS/report_$1.html" -with-timeline "$LOGS/timeline_$1.html" -with-trace "$LOGS/trace_$1.tsv" \
      --run "$RUN" --stage "$1" --storage "$STORAGE" --targets "$TARGETS" --people "$PEOPLE" --people_db "$PEOPLE_DB" --python "$PYTHON" ${LIMITS[@]+"${LIMITS[@]}"} )
  local RC=$?
  echo "Stage $1 finished $(date '+%Y-%m-%d %H:%M') with exit code $RC"
  return $RC
}

# A stub run: both stages here, one after the other
if [[ $STUB -eq 1 ]]; then
  run_stage scan && run_stage pages; exit $?
fi

# Only the pages stage
if [[ "$STAGE" == pages ]]; then
  run_stage pages; RC=$?
  [[ $RC -eq 0 ]] && echo "Pages:  $STORAGE/reports/$RUN/owner_pages/index.html"
  exit $RC
fi

# The scan stage, then (unless STAGE=scan) the pages stage as its own job, with the same settings
run_stage scan; RC=$?
[[ $RC -eq 0 ]] || exit $RC
echo "Report: $STORAGE/reports/weekly/storage_weekly_$RUN.html"
[[ "$STAGE" == scan ]] && exit 0
cd "$PIPE" || exit 1
J=$(sbatch --parsable -J weekly_nf_pages run_weekly.sbatch "$RUN" TARGETS="$TARGETS" PEOPLE="$PEOPLE" PEOPLE_DB="$PEOPLE_DB" PYTHON="$PYTHON" STAGE=pages) \
  || { echo "ERROR: could not submit the pages stage; submit it with: sbatch run_weekly.sbatch $RUN STAGE=pages" >&2; exit 1; }
echo "Pages stage submitted as job $J (log data/scans/logs/weekly_nf_$J.log)"
