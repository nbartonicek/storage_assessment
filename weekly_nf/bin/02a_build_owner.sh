#!/bin/bash
# Frozen copy for weekly_nf (from scripts/owner_pages_v2/02a_build_owner.sbatch); only how it finds the storage folder (STORAGE,
# set by Nextflow) and the scripts beside it changed; PEOPLE (the AD snapshot) can be given.
#SBATCH --partition=rhel_short
#SBATCH --time=0-08:00
#SBATCH --cpus-per-task=1
#SBATCH --mem=16G
#SBATCH --mail-type=FAIL
# Build one owner's pages (cleanup rules 0.7.0) from their split file data/by_owner/<RUN>/<owner>.tsv.gz.
# Submitted by 02_owner_pages.sbatch submit (sets RUN); the array task number is the owner's line
# in reports/<RUN>/owner_pages/owners.tsv. Can also be run by hand for one line:
#   RUN=261118 TASK=5 bash 02a_build_owner.sbatch
#
# For the total and for every volume the owner has files on (/researchers, /home, /scratch/users,
# /johnstone_lab, ...), the same pages as owner_pages_v1:
#   overview.html   the tabbed overview with the time view (as 08b_build_person.R -> 05b)
#   cart.html       the page with the cart and file list (as 05_build_storage_report.R)
#   summary.tsv     green / amber / red totals (+ type_rule, type_year, bam_age) for lab pages
# and index.html puts them under tabs: Total | one tab per volume.
# v2: one R run (build_tabs.R) reads the split once and classifies each tab once, using the frozen
# builders' code in reports/<RUN>/_build. v1 ran two R runs per tab, each on the whole split.
# Reads only the owner's split file (scan lines), never the scanned data, so nothing is recalled.
#
# KIND=lab builds a Lab/Team page the same way instead (submitted by 02_lab_pages.sbatch in this folder):
# the list is reports/<RUN>/lab_pages/labs.tsv, the split data/by_lab/<RUN>, the pages reports/<RUN>/lab_pages.
#
# Added for weekly_nf (5 Dec 2026), for very large pages built a tab at a time (each tab its own task):
#   LIST_TABS=1   only work out the tabs (volumes.tsv, tabs.tsv) and print one line per tab: label, files
#   TAB=label     build only that tab (its messages in build_messages_<label>.txt, a failure in
#                 build_error_<label>.txt); index.html is left to the INDEX_ONLY step
#   INDEX_ONLY=1  only write index.html, once every tab is built (a tab that failed is named in
#                 build_error.txt)
# The split's file count goes to build_tabs.R (SPLIT_FILES), which reads a split over its lumping limit
# in pieces.

set -uo pipefail
umask 077

# This task's owner
# This folder: the current one when it holds the scripts (run by hand), else where sbatch was called
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
STORAGE="${STORAGE:?set STORAGE to the storage project folder}"
RUN="${RUN:?RUN not set: submit with 02_owner_pages.sbatch}"
TASK="${SLURM_ARRAY_TASK_ID:-${TASK:?run as an array job, or set TASK}}"
BUILD="$STORAGE/reports/$RUN/_build"
KIND="${KIND:-owner}"
case "$KIND" in
  owner) LIST="$STORAGE/reports/$RUN/owner_pages/owners.tsv"; SPLIT_DIR="$STORAGE/data/by_owner/$RUN"; PAGES="$STORAGE/reports/$RUN/owner_pages" ;;
  lab)   LIST="$STORAGE/reports/$RUN/lab_pages/labs.tsv";     SPLIT_DIR="$STORAGE/data/by_lab/$RUN";   PAGES="$STORAGE/reports/$RUN/lab_pages" ;;
  *) echo "ERROR: KIND must be owner or lab, got: $KIND" >&2; exit 1 ;;
esac
# The archive-area FASTQ list for this run (../fastq_v1/02_archive_list.sh, rules 0.7.1) if there is one,
# else the 3 Nov repository list; REPO_LIST=... overrides both
REPO="$STORAGE/data/repository/repo_fastqs_hashed_archive_$RUN.tsv.gz"
[[ -f "$REPO" ]] || REPO="$STORAGE/data/repository/repo_fastqs_hashed_2026-11-03.tsv.gz"
REPO="${REPO_LIST:-$REPO}"
PEOPLE="${PEOPLE:-$STORAGE/data/people/$RUN/people.tsv}"
LINE="$(LC_ALL=C awk -v n=$((TASK + 1)) 'NR == n' "$LIST")"
IFS=$'\t' read -r OWNER FILE FILES BYTES DIR <<< "$LINE"
if [[ ! "$DIR" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then echo "ERROR: task $TASK: not a plain folder name: $DIR" >&2; exit 1; fi
SPLIT="$SPLIT_DIR/$FILE"
DEST="$PAGES/$DIR"

# What the build needs
if ! command -v Rscript > /dev/null; then echo "ERROR: R is not available. Activate r_env, then submit again." >&2; exit 1; fi
for f in "$SPLIT" "$REPO" "$BUILD/rules/cleanup_rules.yaml" "$BUILD/scripts/storage_data.R" "$SCRIPTS/build_tabs.R" "$SCRIPTS/tabs_lib.R"; do
  [[ -f "$f" ]] || { echo "ERROR: not found: $f" >&2; exit 1; }
done

# Pages already built are kept, unless REBUILD is set
if [[ -z "${REBUILD:-}" && -f "$DEST/index.html" ]]; then echo "$OWNER: pages up to date, skipping"; exit 0; fi
mkdir -p "$DEST" || exit 1
TAB="${TAB:-}"
# A whole build (or the start of a tab-by-tab one) clears old errors; one tab clears only its own
if [[ -n "$TAB" ]]; then rm -f "$DEST/build_error_$TAB.txt"; elif [[ -z "${INDEX_ONLY:-}" ]]; then rm -f "$DEST"/build_error*.txt; fi

# The owner's volumes, largest first: /<top folder>, or /scratch/<second folder> for /scratch.
# Columns of the split file: size, alloc_blocks, mtime, inode, nlinks, owner, path (7th onwards).
# A tab or index task reuses those of the tab list step when they are newer than the split.
if [[ ( -n "$TAB" || -n "${INDEX_ONLY:-}" ) && -s "$DEST/volumes.tsv" && "$DEST/volumes.tsv" -nt "$SPLIT" ]]; then :; else
gzip -dc "$SPLIT" | LC_ALL=C awk -F'\t' 'NR > 1 { n = split($7, a, "/"); if (n < 3) next
    v = "/" a[2]; if (a[2] == "scratch" && n > 3) v = v "/" a[3]
    b[v] += $1; c[v]++ }
  END { for (v in b) printf "%s\t%d\t%.0f\n", v, c[v], b[v] }' | sort -t$'\t' -k3,3nr > "$DEST/volumes.tsv"
fi
if [[ ! -s "$DEST/volumes.tsv" ]]; then echo "$OWNER: no files" > "$DEST/build_note.txt"; echo "$OWNER: no files, no pages"; exit 0; fi

# The tabs: one per volume (folders under the volume are the projects); with several volumes, also
# a total first (two folder levels make a project: researchers/<person>, johnstone_lab/<project>)
TABS=()
NV=$(wc -l < "$DEST/volumes.tsv" | tr -d ' ')
{ printf 'label\troot\tproject_level\n'
  if [[ "$NV" -gt 1 ]]; then printf 'total\t/\t2\n'; TABS+=("total|Total"); fi
  while IFS=$'\t' read -r V C B; do
    L="$(echo "${V#/}" | tr '/' '_')"
    printf '%s\t%s\t1\n' "$L" "$V"
    TABS+=("$L|$V")
  done < "$DEST/volumes.tsv"; } > "$DEST/tabs.tsv"

# LIST_TABS: the tabs and their files (the Total: all of them), for the tab-by-tab build; nothing built
if [[ -n "${LIST_TABS:-}" ]]; then
  [[ "$NV" -gt 1 ]] && printf 'total\t%s\n' "$FILES"
  while IFS=$'\t' read -r V C B; do printf '%s\t%s\n' "$(echo "${V#/}" | tr '/' '_')" "$C"; done < "$DEST/volumes.tsv"
  exit 0
fi

# Build every tab in one R run (or only TAB), from the frozen builders' folder (rules, templates,
# functions). On failure the first error goes to build_error.txt (build_error_<TAB>.txt), as in v1;
# all messages stay in build_messages.txt (build_messages_<TAB>.txt). INDEX_ONLY builds nothing here.
SFX="${TAB:+_$TAB}"
if [[ -z "${INDEX_ONLY:-}" ]]; then
  cd "$BUILD/scripts" || exit 1
  echo "$(date '+%F %H:%M') $OWNER: building ${TAB:-${#TABS[@]} tab(s)} from $FILES files"
  if ! TAB="$TAB" SPLIT_FILES="$FILES" REPO_FILE="$REPO" REGISTER=none Rscript "$SCRIPTS/build_tabs.R" "$SPLIT" "$DEST/tabs.tsv" "$DEST" "$OWNER" 2> "$DEST/build_messages$SFX.txt"; then
    grep -h -m1 -A1 '^Error' "$DEST/build_messages$SFX.txt" 2> /dev/null | tr '\n\t' '  ' > "$DEST/build_error$SFX.txt"
    [[ -s "$DEST/build_error$SFX.txt" ]] || tail -3 "$DEST/build_messages$SFX.txt" | tr '\n\t' '  ' > "$DEST/build_error$SFX.txt"
    echo "ERROR: $OWNER${TAB:+ tab $TAB}: $(cat "$DEST/build_error$SFX.txt")" >&2; exit 1
  fi
  # One tab: the index is the INDEX_ONLY step's
  if [[ -n "$TAB" ]]; then echo "$OWNER: built tab $TAB in $DEST/$TAB"; exit 0; fi
else
  # Every tab must have its pages; the ones that don't are named in build_error.txt (index.html is
  # still written, so the built tabs can be opened)
  MISSING=""
  for t in "${TABS[@]}"; do [[ -f "$DEST/${t%%|*}/cart.html" ]] || MISSING+=" ${t%%|*}"; done
  if [[ -n "$MISSING" ]]; then echo "tabs not built:$MISSING (see build_error_<tab>.txt)" > "$DEST/build_error.txt"; fi
  # The note on combined small files: the Total's, or the only tab's
  rm -f "$DEST/lumped.txt"
  if [[ -f "$DEST/lumped_total.txt" ]]; then cp "$DEST/lumped_total.txt" "$DEST/lumped.txt"
  elif [[ "$NV" -eq 1 && -f "$DEST/lumped_${TABS[0]%%|*}.txt" ]]; then cp "$DEST/lumped_${TABS[0]%%|*}.txt" "$DEST/lumped.txt"; fi
fi

# The rules version, for the page note
RULES_V="$(LC_ALL=C awk '/^version:/ { print $2; exit }' "$BUILD/rules/cleanup_rules.yaml")"
# The person's name from the AD snapshot, if there is one (a Lab/Team page: its name)
if [[ "$KIND" == lab ]]; then
  TITLE="$OWNER"
  NOTE="Files of this Lab/Team in full scan $RUN, cleanup rules $RULES_V: files owned by its people, and Core Bioinformatics files in its folders. Tabs: all volumes together, then each volume."
else
  NAME="$(LC_ALL=C awk -F'\t' -v k="$OWNER" 'NR > 1 && $1 == k && $7 != "" { print $7; exit }' "$PEOPLE" 2> /dev/null)"
  TITLE="${NAME:+$NAME ($OWNER)}"; TITLE="${TITLE:-$OWNER}"
  NOTE="Files owned by this account in full scan $RUN, cleanup rules $RULES_V. Tabs: all volumes together, then each volume."
fi
# A very large split had its small files combined (build_tabs.R): say so on the page
if [[ -f "$DEST/lumped.txt" ]]; then
  IFS=$'\t' read -r LMB LN < "$DEST/lumped.txt"
  NOTE="$NOTE To fit in memory, $LN files under $LMB were combined into one row per folder and file type: sizes and file counts are exact, but those small files' colours are approximate and the file lists show the combined rows."
fi

# index.html: volume tabs on top, and within each tab a switch between the overview (with the
# time view) and the cart page. Pages load only when their tab is opened.
TAB_JS=""; for t in "${TABS[@]}"; do TAB_JS+="[\"${t%%|*}\",\"${t#*|}\"],"; done
SIZES="$(LC_ALL=C awk -F'\t' '{ printf "\"%s\":%s,", $1, $3 }' "$DEST/volumes.tsv")"
cat > "$DEST/index.html" <<HTML
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Storage: $TITLE</title>
<style>
  :root { --bg:#fff; --fg:#222; --muted:#666; --line:#ddd; --accent:#2C6E9B; }
  @media (prefers-color-scheme: dark) { :root { --bg:#1b1d20; --fg:#e8e8e8; --muted:#aaa; --line:#3a3d42; --accent:#7FA7C9; } }
  body { margin:0; font:14px/1.4 system-ui, sans-serif; background:var(--bg); color:var(--fg); }
  header { padding:10px 16px; border-bottom:1px solid var(--line); }
  h1 { font-size:18px; margin:0 0 6px; }
  .note { color:var(--muted); font-size:12px; }
  nav { display:flex; flex-wrap:wrap; gap:4px; margin-top:8px; }
  nav button, .views button { border:1px solid var(--line); background:transparent; color:var(--fg); padding:5px 10px; border-radius:4px; cursor:pointer; }
  nav button.on, .views button.on { background:var(--accent); border-color:var(--accent); color:#fff; }
  .views { display:flex; gap:4px; margin-top:6px; }
  iframe { width:100%; height:calc(100vh - 120px); border:0; }
</style></head>
<body>
<header>
  <h1>Storage: $TITLE</h1>
  <div class="note">$NOTE</div>
  <nav id="tabs"></nav>
  <div class="views"><button id="v-overview" class="on">Overview (by time)</button><button id="v-cart">Cart and files</button></div>
</header>
<iframe id="page" title="Storage page"></iframe>
<script>
  const tabs = [$TAB_JS], sizes = {$SIZES};
  let tab = tabs[0][0], view = "overview";
  const tib = b => (b / 1024 ** 4).toFixed(2) + " TiB";
  function show() {
    document.getElementById("page").src = tab + "/" + view + ".html";
    document.querySelectorAll("#tabs button").forEach(b => b.classList.toggle("on", b.dataset.t === tab));
    document.getElementById("v-overview").classList.toggle("on", view === "overview");
    document.getElementById("v-cart").classList.toggle("on", view === "cart");
  }
  for (const [t, label] of tabs) {
    const b = document.createElement("button"); b.dataset.t = t;
    b.textContent = label + (sizes[label] !== undefined ? " · " + tib(sizes[label]) : "");
    b.onclick = () => { tab = t; show(); }; document.getElementById("tabs").appendChild(b);
  }
  document.getElementById("v-overview").onclick = () => { view = "overview"; show(); };
  document.getElementById("v-cart").onclick = () => { view = "cart"; show(); };
  show();
</script>
</body></html>
HTML
echo "$OWNER: built ${#TABS[@]} tab(s) in $DEST"
