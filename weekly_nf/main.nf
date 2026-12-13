#!/usr/bin/env nextflow
// Weekly storage scan: scans every volume in the targets list, builds the run's tables, places the data
// in Labs/Teams, and writes the weekly tally and the trend report (scratch / primary / Mediaflux / tape,
// per volume and per Lab/Team, across weeks).
//
// Started by run_weekly.sbatch (one command a week); see README.md. Parameters (nextflow.config):
//   --run       run name, YYMMDD (or YYMMDD_name for a test); all results of the run sit under it
//   --storage   the storage project folder (data/, reports/)
//   --targets   targets list: label, folder, depth, exclude, method (data/lists/weekly_targets.tsv)
//   --people    AD snapshot: owner -> person, department (data/people/<RUN>/people.tsv)
//   --people_db the people database (data/people_db/people.tsv): Lab/Team of each removal workbook
//   --python    Python with openpyxl, for the workbooks
//   --stage     scan (scans to tables, trend report and splits) or pages (pages and their index, from
//               the scan stage's results); run_weekly.sbatch runs scan, then submits pages
//
// Results go where the full scan put them, so every existing page and tool keeps working:
//   data/scans/<RUN>/<target>/...        scans, one per folder, with status.tsv
//   reports/<RUN>/tables/                run tables (aggregate, by_target, by_lab_area, ...)
//   reports/<RUN>/weekly/                weekly tally (per volume, per Lab/Team)
//   reports/weekly/storage_weekly_<RUN>.html   trend report across all weekly runs
//   data/by_owner/<RUN>/, data/by_lab/<RUN>/   the scans split by file owner and by Lab/Team
//   reports/<RUN>/owner_pages/<owner>/, lab_pages/<lab>/   each person's and Lab/Team's pages (v2 builder),
//                                        and owner_pages/index.html, the index of all pages
//
// Never recalls anything: scans read folder listings and file details only (find -printf, or sudo ls
// and sudo stat, which the sudo rule allows without a password); later steps read only the scans.

// ---------- Scanning ----------

// List one target into data/scans/<RUN>/<target>/ and write one line per folder to scan (units.tsv).
// The folder lists are fixed once made, so a resumed run scans the same folders.
process LIST_TARGET {
    tag "${label}"

    input:
    tuple val(label), val(folder), val(depth), val(exclude), val(method), val(split)

    output:
    path 'units.tsv', emit: units
    tuple val(label), val(folder), val(method), emit: other

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/list_target.sh' '${params.run}' '${label}' '${folder}' '${depth}' '${exclude}' '${method}' '${split}'
    """

    stub:
    """
    printf '%s\\t.\\tstub_a\\tdata/scans/${params.run}/${label}\\t${folder}/stub_a\\t0\\n%s\\t.\\tstub_b\\tdata/scans/${params.run}/${label}\\t${folder}/stub_b\\t0\\n' '${label}' '${label}' > units.tsv
    """
}

// Scan one folder (person, project, team) with find, or with sudo ls when it is locked to you. At most
// params.throttle run at once, to keep the load on the file system down. A folder goes to the long
// partition on its second try. Folders known to take more than 8 h (params.long_folders) are scanned
// by SCAN_LONG instead, so they never hold these slots.
process SCAN_UNIT {
    tag "${label}/${group}/${unit}"
    maxForks params.throttle
    queue { task.attempt > 1 ? 'rhel_long' : 'rhel_short' }
    time { task.attempt > 1 ? '3d' : '8h' }

    input:
    tuple val(label), val(group), val(unit), val(grel), val(folder), val(sudo)

    output:
    val label

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/scan_unit.sh' '${grel}' '${unit}' '${folder}' '${sudo}'
    """

    stub:
    """
    echo "stub: would scan ${folder} (sudo ${sudo}) into ${grel}/people/${unit}"
    """
}

// The same scan for the folders known to take more than 8 h (params.long_folders, and those that failed
// or took params.auto_long_hours or more in the last run): straight to the
// long partition (in run 261129 a first try of /pipeline/Archives ran 8 h on rhel_short for nothing),
// at most params.long_throttle at once, in a lane of their own so the other folders keep their slots
process SCAN_LONG {
    tag "${label}/${group}/${unit}"
    maxForks params.long_throttle
    queue 'rhel_long'
    time '3d'

    input:
    tuple val(label), val(group), val(unit), val(grel), val(folder), val(sudo)

    output:
    val label

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/scan_unit.sh' '${grel}' '${unit}' '${folder}' '${sudo}'
    """

    stub:
    """
    echo "stub: would scan ${folder} (sudo ${sudo}) into ${grel}/people/${unit} (long lane)"
    """
}

// Files lying directly in a target (or its group folders) and folders with odd names, which the
// per-folder scans don't cover, so nothing is left out silently
process SCAN_OTHER {
    tag "${label}"
    maxForks 1

    input:
    tuple val(label), val(folder), val(method)

    output:
    val label

    script:
    def sudo = method == 'sudo' ? 1 : 0
    """
    export STORAGE='${params.storage}'
    T='${params.storage}/data/scans/${params.run}/${label}'
    SCAN_SUDO=${sudo} bash '${projectDir}/bin/01c_scan_other.sh' "\$T/_other" '${folder}' "\$T/groups.list" "\$T/other.list0"
    """

    stub:
    """
    echo "stub: would scan loose files and odd-named folders of ${folder}"
    """
}

// A whole target whose top folder is locked to you (method sudo_whole): one sudo ls pass, split into the
// usual per-folder layout. A target already scanned in this run is skipped.
process SCAN_WHOLE {
    tag "${label}"
    maxForks params.whole_forks

    input:
    tuple val(label), val(folder)

    output:
    val label

    script:
    """
    export STORAGE='${params.storage}'
    T='${params.storage}/data/scans/${params.run}/${label}'
    if [[ -f "\$T/target.txt" ]]; then echo "${label}: already scanned in run ${params.run}, skipping"; exit 0; fi
    RUN='${params.run}' TARGETS_FILE='${params.targets}' bash '${projectDir}/bin/02a_scan_sudo_ls.sh' '${label}'
    """

    stub:
    """
    echo "stub: would scan all of ${folder} with sudo ls"
    """
}

// ---------- After the scans ----------

// Recall check: re-stats a sample of the files that were archived at scan time, to show the scan brought
// nothing back from tape (stat only, with sudo for locked folders). The result is shown in the report.
process RECALL_CHECK {
    tag "${params.run}"

    input:
    val scanned

    output:
    val 'recall_done'

    script:
    """
    export STORAGE='${params.storage}'
    N_SAMPLE=${params.recall_sample} RECALL_SUDO=1 bash '${projectDir}/bin/03_recall_check.sh' '${params.storage}/data/scans/${params.run}'
    """

    stub:
    """
    echo "stub: would re-stat ${params.recall_sample} archived files per scan"
    """
}

// Tables for the run: every scan aggregated once (each share counted once), job status, summaries
process ANALYSE {
    tag "${params.run}"

    input:
    val scanned

    output:
    val 'tables_done'

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/04_analyse.sh' '${params.run}' ${task.cpus}
    """

    stub:
    """
    echo "stub: would build reports/${params.run}/tables"
    """
}

// Lab/Team of every file owner, from the AD snapshot and the lab tables in data/lists; records which
// snapshot was used, for the report
process LABS {
    tag "${params.run}"

    input:
    val tables

    output:
    val 'labs_done'

    script:
    """
    export STORAGE='${params.storage}'
    python3 '${projectDir}/bin/collate_storage_by_lab.py' '${params.run}' --people '${params.people}'
    mkdir -p '${params.storage}/reports/${params.run}/weekly'
    echo '${params.people}' > '${params.storage}/reports/${params.run}/weekly/ad_snapshot.txt'
    """

    stub:
    """
    echo "stub: would place owners in Labs/Teams with ${params.people}"
    """
}

// Weekly tally: scratch / primary / Mediaflux and only-on-tape, per volume and per Lab/Team
process TALLY {
    tag "${params.run}"

    input:
    val labs

    output:
    val 'tally_done'

    script:
    """
    Rscript '${projectDir}/bin/weekly_tally.R' '${params.storage}' '${params.run}'
    """

    stub:
    """
    echo "stub: would write reports/${params.run}/weekly/tally_*.tsv"
    """
}

// Trend report across every weekly run up to this one (test runs only when this run is a test).
// Rendered in the task folder, so nothing is written next to the pipeline's files.
process TRENDS {
    tag "${params.run}"

    input:
    val tally
    val recall

    output:
    val 'report_done'

    script:
    def tests = params.run ==~ /.*_.*/ ? 'TRUE' : 'FALSE'
    """
    cp '${projectDir}/assets/weekly_trends.Rmd' .
    mkdir -p '${params.storage}/reports/weekly'
    Rscript -e 'rmarkdown::render("weekly_trends.Rmd", output_dir = "${params.storage}/reports/weekly",
      output_file = "storage_weekly_${params.run}.html", intermediates_dir = getwd(), knit_root_dir = getwd(),
      params = list(storage = "${params.storage}", latest = "${params.run}", include_tests = ${tests}))'
    """

    stub:
    """
    echo "stub: would write reports/weekly/storage_weekly_${params.run}.html"
    """
}

// ---------- After the scans: FASTQ, copies, estimator, removal packages ----------
// (until 5 Dec 2026 run by hand after each run: scripts/fastq_v1, estimator_v2, remove_v1)

// The run's FASTQ database: every FASTQ in every scan, with volume, owner, size, date and path, and
// the summary tables of the FASTQ report (data/fastq/<RUN>/)
process FASTQ_DB {
    tag "${params.run}"

    input:
    val scanned

    output:
    val 'fastq_done'

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/fastq_db.sh' '${params.run}' ${task.cpus}
    """

    stub:
    """
    echo "stub: would write data/fastq/${params.run}/fastq_files.tsv.gz"
    """
}

// The archive-area FASTQ list of the run and its hashed lists (data/repository/*archive_<RUN>*), which
// the pages compare FASTQs against (rules G4, A1), instead of the old 3 Nov /pipeline list
process ARCHIVE_LIST {
    tag "${params.run}"
    // A failure stops the run, but lets the tasks already running finish (a resume keeps them)
    errorStrategy 'finish'

    input:
    val fastq

    output:
    val 'archive_done'

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/archive_list.sh' '${params.run}' '${projectDir}/builders'
    """

    stub:
    """
    echo "stub: would write data/repository/repo_fastqs_hashed_archive_${params.run}.tsv.gz"
    """
}

// Estimator step 1: files of 1 GB or more across all volumes; same name and size = copies; the
// /pipeline copy (else the oldest) stays, the others are extra (data/estimator/<RUN>/extra_copies.tsv.gz)
process COPIES {
    tag "${params.run}"

    input:
    val scanned

    output:
    val 'copies_done'

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/copies.sh' '${params.run}' ${task.cpus}
    """

    stub:
    """
    echo "stub: would write data/estimator/${params.run}/extra_copies.tsv.gz"
    """
}

// The scans of the run in batches, for the estimator and the removal packages (a few hundred tasks
// rather than one per scan); a very large scan is a batch of its own, with more memory
process SCAN_TASKS {
    tag "${params.run}"

    input:
    val copies

    output:
    path 'batches.tsv'

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/scan_tasks.sh' '${params.run}' ${params.batch_scans} ${params.batch_files} ${params.solo_files}
    """

    stub:
    """
    printf '1\\t50\\t1000\\t0\\n51\\t51\\t9000000\\t1\\n' > batches.tsv
    """
}

// Estimator step 2: one summary per scan (category, origin, age, copies, per owner), batch by batch.
// A batch that fails is tried again with twice the memory (finished scans are kept); after that its
// failed scans are left out of the page and the rest carry on.
process CUBE {
    tag "lines ${first}-${last}"
    maxForks params.batch_forks
    memory { "${(solo ? params.cube_solo_gb : params.cube_gb) * task.attempt} GB" }
    queue { task.attempt > 1 ? 'rhel_long' : 'rhel_short' }
    time { task.attempt > 1 ? '3d' : '8h' }
    errorStrategy { task.attempt < 3 ? 'retry' : 'ignore' }
    maxRetries 2

    input:
    tuple val(first), val(last), val(files), val(solo)

    output:
    val first

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/per_scan.sh' cube '${params.run}' ${first} ${last}
    """

    stub:
    """
    echo "stub: would summarise scans ${first}-${last} (${files} files) for the estimator"
    """
}

// Estimator step 3: the removal estimator page (reports/<RUN>/estimator/storage_removal_estimator.html),
// with each summary's Lab/Team from the lab step's folder view
process ESTIMATOR {
    tag "${params.run}"

    input:
    val cubes
    val labs

    output:
    val 'estimator_done'

    script:
    """
    Rscript '${projectDir}/bin/estimator_build.R' '${params.run}' '${params.storage}' '${projectDir}/assets/estimator_template.html'
    """

    stub:
    """
    echo "stub: would write reports/${params.run}/estimator/storage_removal_estimator.html"
    """
}

// Removal packages, per scan: every removable file of 10 MB or more (extra copies from 1 GB, Nextflow
// work, Cromwell, SAM, temporary alignments, QC BAM copies, Cell Ranger internals, caches). Batches
// and retries as for the estimator.
process REMOVE {
    tag "lines ${first}-${last}"
    maxForks params.batch_forks
    memory { "${(solo ? params.remove_solo_gb : params.remove_gb) * task.attempt} GB" }
    queue { task.attempt > 1 ? 'rhel_long' : 'rhel_short' }
    time { task.attempt > 1 ? '3d' : '8h' }
    errorStrategy { task.attempt < 3 ? 'retry' : 'ignore' }
    maxRetries 2

    input:
    tuple val(first), val(last), val(files), val(solo)

    output:
    val first

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/per_scan.sh' remove '${params.run}' ${first} ${last}
    """

    stub:
    """
    echo "stub: would list removable files of scans ${first}-${last} (${files} files)"
    """
}

// The "please remove" package of every file owner (reports/<RUN>/remove_packages/<owner>/
// files_to_remove.csv, README.txt) and remove_packages_by_owner.tsv; names from the AD snapshot
process REMOVE_COMBINE {
    tag "${params.run}"

    input:
    val removes

    output:
    val 'packages_done'

    script:
    """
    PEOPLE='${params.people}' Rscript --vanilla '${projectDir}/bin/remove_combine.R' '${params.run}' '${params.storage}'
    """

    stub:
    """
    echo "stub: would write reports/${params.run}/remove_packages/"
    """
}

// ---------- Owner and Lab/Team pages (the owner_pages_v2 builder) ----------

// Every scan line of the run, split into one file per owner (same columns as a scan); a share mounted
// twice is read once. Needs only the scans, so it runs beside the tables.
process SPLIT_OWNERS {
    tag "${params.run}"

    input:
    val scanned

    output:
    val 'owners_split'

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/split_by_owner.sh' '${params.run}' ${task.cpus}
    """

    stub:
    """
    echo "stub: would split data/scans/${params.run} by owner into data/by_owner/${params.run}"
    """
}

// The same files split by Lab/Team: a file counts to its owner's Lab/Team, except that Core
// Bioinformatics files count to the Lab/Team whose folder holds them (the lab step's folder view)
process SPLIT_LABS {
    tag "${params.run}"

    input:
    val owners_split
    val labs

    output:
    val 'labs_split'

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/split_by_lab.sh' '${params.run}' ${task.cpus}
    """

    stub:
    """
    echo "stub: would split the run by Lab/Team into data/by_lab/${params.run}"
    """
}

// The pages to build, owner or Lab/Team, each with its memory (v2's plan); copies the pipeline's
// builders into reports/<RUN>/_build once, so every page of the run uses the same code
process PLAN_PAGES {
    tag "${kind}"

    input:
    val kind

    output:
    path 'plan.tsv'

    script:
    """
    export STORAGE='${params.storage}'
    bash '${projectDir}/bin/plan_pages.sh' '${kind}' '${params.run}' '${projectDir}/builders' ${params.page_max_gb}
    if grep -q \$'\\r' plan.tsv; then echo "ERROR: plan.tsv holds a carriage return" >&2; exit 1; fi
    """

    stub:
    """
    printf '${kind}\\t1\\t16\\tstub_${kind}_a\\t1000\\n${kind}\\t2\\t128\\tstub_${kind}_b\\t9000000\\n' > plan.tsv
    """
}

// One person's or Lab/Team's pages: Total and one tab per volume, overview and cart (v2: one R run).
// Memory as planned; one that fails gets one more try with twice the memory, then is left
// (build_error.txt in its folder) and the rest carry on. The long partition takes pages over 64 GB,
// pages over params.long_page_files files (in run 261129 the 21 M-file Bowtell lab page needed 12 h)
// and every second try (a first try may have run out of time).
process BUILD_PAGE {
    tag "${kind} ${name}"
    maxForks params.page_forks
    memory { "${mem * task.attempt} GB" }
    queue { mem * task.attempt > 64 || (files as long) > params.long_page_files || task.attempt > 1 ? 'rhel_long' : 'rhel_short' }
    time { mem * task.attempt > 64 || (files as long) > params.long_page_files || task.attempt > 1 ? '3d' : '8h' }
    errorStrategy { task.attempt < 2 ? 'retry' : 'ignore' }
    maxRetries 1

    input:
    tuple val(kind), val(index), val(mem), val(name), val(files)

    output:
    val name

    script:
    """
    export STORAGE='${params.storage}'
    RUN='${params.run}' TASK=${index} KIND=${kind} PEOPLE='${params.people}' REBUILD=1 bash '${projectDir}/bin/02a_build_owner.sh'
    """

    stub:
    """
    echo "stub: would build the ${kind} pages of ${name} (${files} files, ${mem} GB)"
    """
}

// Very large pages (over params.tab_page_files files) are built a tab at a time, each tab its own task,
// so the volume tabs build side by side and each reads only its volume's lines. First the page's tabs
// and each one's memory (as the page plan: 10 GB per million files plus 4, or 2 GB per million plus 16
// when the whole split's small files are combined, in doubling steps from 16 GB)
process PAGE_TABS {
    tag "${kind} ${name}"

    input:
    tuple val(kind), val(index), val(mem), val(name), val(files)

    output:
    tuple val(kind), val(index), val(name), path('tabs_mem.tsv')

    script:
    """
    export STORAGE='${params.storage}'
    RUN='${params.run}' TASK=${index} KIND=${kind} PEOPLE='${params.people}' REBUILD=1 LIST_TABS=1 bash '${projectDir}/bin/02a_build_owner.sh' > tabs.tsv
    LC_ALL=C awk -F'\t' -v OFS='\t' -v all=${files} -v la=\${LUMP_ABOVE:-5000000} -v per=\${GB_PER_M:-10} -v lp=\${LUMP_GB_PER_M:-2} -v max=${params.page_max_gb} '
      { need = (all > la) ? \$2 / 1e6 * lp + 16 : \$2 / 1e6 * per + 4; m = 16; while (m < need) m *= 2; if (m > max) m = max
        print \$1, m, \$2 }' tabs.tsv > tabs_mem.tsv
    echo "${name}: \$(wc -l < tabs_mem.tsv | tr -d ' ') tabs"
    """

    stub:
    """
    printf 'total\t128\t${files}\nvolume_a\t64\t1000\n' > tabs_mem.tsv
    """
}

// One tab of a very large page; memory, partition and retries as BUILD_PAGE
process BUILD_TAB {
    tag "${kind} ${name} ${tab}"
    maxForks params.page_forks
    memory { "${mem * task.attempt} GB" }
    queue { mem * task.attempt > 64 || (files as long) > params.long_page_files || task.attempt > 1 ? 'rhel_long' : 'rhel_short' }
    time { mem * task.attempt > 64 || (files as long) > params.long_page_files || task.attempt > 1 ? '3d' : '8h' }
    errorStrategy { task.attempt < 2 ? 'retry' : 'ignore' }
    maxRetries 1

    input:
    tuple val(kind), val(index), val(name), val(tab), val(mem), val(files)

    output:
    val name

    script:
    """
    export STORAGE='${params.storage}'
    RUN='${params.run}' TASK=${index} KIND=${kind} PEOPLE='${params.people}' REBUILD=1 TAB='${tab}' bash '${projectDir}/bin/02a_build_owner.sh'
    """

    stub:
    """
    echo "stub: would build tab ${tab} of ${kind} ${name} (${files} files, ${mem} GB)"
    """
}

// A tab-by-tab page's index.html, once every tab task has ended (a tab that failed is named in the
// page's build_error.txt)
process PAGE_ASSEMBLE {
    tag "${kind} ${name}"

    input:
    tuple val(kind), val(index), val(mem), val(name), val(files), val(tabs_done)

    output:
    val name

    script:
    """
    export STORAGE='${params.storage}'
    RUN='${params.run}' TASK=${index} KIND=${kind} PEOPLE='${params.people}' REBUILD=1 INDEX_ONLY=1 bash '${projectDir}/bin/02a_build_owner.sh'
    """

    stub:
    """
    echo "stub: would write the index of ${kind} ${name}"
    """
}

// The index of all pages (Labs/Teams with their people and links). The lab step runs again first, now
// that the pages exist, so the index shows each person's green / amber / red.
process PAGES_INDEX {
    tag "${params.run}"

    input:
    val pages

    output:
    val 'index_done'

    script:
    """
    export STORAGE='${params.storage}'
    python3 '${projectDir}/bin/collate_storage_by_lab.py' '${params.run}' --people '${params.people}'
    cp '${projectDir}/assets/pages_index.Rmd' .
    Rscript -e 'rmarkdown::render("pages_index.Rmd", output_file = "index.html", output_dir = "${params.storage}/reports/${params.run}/owner_pages",
      intermediates_dir = getwd(), knit_root_dir = getwd(), params = list(run = "${params.run}", storage = "${params.storage}"))'
    """

    stub:
    """
    echo "stub: would write reports/${params.run}/owner_pages/index.html"
    """
}

// ---------- Removal workbooks, per person and per Lab/Team ----------

// The owners with a removal package (from the scan stage), largest first, for the workbooks
process WORKBOOK_LIST {
    tag "${params.run}"

    input:
    val pages

    output:
    path 'packages.txt'

    script:
    """
    F='${params.storage}/reports/${params.run}/remove_packages/remove_packages_by_owner.tsv'
    [[ -f "\$F" ]] || { echo "ERROR: no removal packages for ${params.run}: \$F (scan stage step REMOVE_COMBINE)" >&2; exit 1; }
    LC_ALL=C awk -F'\\t' 'NR == 1 { for (i = 1; i <= NF; i++) c[\$i] = i; next } { print \$c["total_TB"] "\\t" \$c["package"] }' "\$F" \\
      | LC_ALL=C sort -t\$'\\t' -k1,1gr | cut -f2 > packages.txt
    echo "\$(wc -l < packages.txt | tr -d ' ') owners with a removal package"
    """

    stub:
    """
    printf 'stub_owner_a\\nstub_owner_b\\n' > packages.txt
    """
}

// Removal workbooks (one Excel file per person: Summary, one sheet per kind of removal, Check first),
// a batch of owners per task, into reports/<RUN>/remove_workbooks/ (needs the owners' pages: their
// file lists). A batch that fails is tried once more; its failed owners are then left out.
process WORKBOOKS {
    tag "${packages[0]} +${packages.size() - 1}"
    maxForks params.page_forks
    memory '16 GB'
    errorStrategy { task.attempt < 2 ? 'retry' : 'ignore' }
    maxRetries 1

    input:
    val packages

    output:
    val packages

    script:
    def W = "${params.storage}/reports/${params.run}/remove_workbooks"
    """
    '${params.python}' '${projectDir}/bin/person_excel.py' '${params.run}' '${params.storage}' '${W}' '${W}/summary' ${packages.collect { p -> "'${p}'" }.join(' ')}
    """

    stub:
    """
    echo "stub: would write the removal workbooks of ${packages.join(', ')}"
    """
}

// The workbooks per Lab/Team (people database's lab_team): a folder each with its people's workbooks
// and an overview, and a zip of it (reports/<RUN>/remove_packages_by_lab/)
process LAB_FOLDERS {
    tag "${params.run}"

    input:
    val workbooks

    output:
    val 'lab_folders_done'

    script:
    """
    '${params.python}' '${projectDir}/bin/lab_folders.py' '${params.run}' '${params.storage}' '${params.people_db}'
    """

    stub:
    """
    echo "stub: would write reports/${params.run}/remove_packages_by_lab/ (folders and zips)"
    """
}

// ---------- The workflow ----------

workflow {
    // Every parameter the run needs, checked before anything starts (no defaults guessed here:
    // run_weekly.sbatch fills them in and says which files it used)
    if (!params.run || !(params.run ==~ /[0-9]{6}(_[A-Za-z0-9]+)?/)) error "Give --run YYMMDD (or YYMMDD_name for a test)"
    if (!(params.stage in ['scan', 'pages'])) error "Give --stage scan or --stage pages, got: ${params.stage}"
    ['storage', 'targets', 'people', 'people_db', 'python'].each { k ->
        if (!params[k]) error "Give --${k}"
        if (!file(params[k]).exists()) error "--${k} not found: ${params[k]}"
    }

    // The run comes in two stages, each its own Slurm job with its own time limit (run 261129 ran out
    // of its 3 days in the pages): scan (scans to tables, report and splits), then pages
    if (params.stage == 'scan') {
        SCAN_STAGE()
    } else {
        PAGES_STAGE()
    }
}

// A trace's realtime as Nextflow writes it, e.g. "1d 5h 59m 52s" or "850ms", in hours
def realtimeHours(t) {
    def unit = [ms: 1 / 3600000.0, d: 24.0, h: 1.0, m: 1 / 60.0, s: 1 / 3600.0]
    return t.trim().split(/\s+/).collect { p ->
        def m = p =~ /^([\d.]+)(ms|d|h|m|s)$/
        m ? (m[0][1] as double) * unit[m[0][2]] : 0.0
    }.sum()
}

// The folder scans (label/group/unit, as in their tag) that failed or took params.auto_long_hours or
// more in the last weekly run: the newest run named YYMMDD before this one with a trace_scan.tsv.
// Read from Nextflow's own trace, so nothing is scanned or opened to find them. A folder that failed
// for another reason goes to rhel_long too, which costs nothing but a longer queue.
def slowLastRun() {
    def hours = params.auto_long_hours as double
    if (hours <= 0) {
        return [] as Set
    }
    def logs = file("${params.storage}/data/nf_work/logs")
    def runs = logs.exists() ? logs.list().findAll { d -> d ==~ /\d{6}/ && d < params.run.take(6) && file("${logs}/${d}/trace_scan.tsv").exists() }.sort() : []
    if (!runs) {
        log.info "Slow folders from the last run: none (no earlier run with a trace)"
        return [] as Set
    }
    def trace = file("${logs}/${runs[-1]}/trace_scan.tsv")
    def rows = trace.readLines()
    def head = rows[0].split('\t') as List
    def iName = head.indexOf('name')
    def iStatus = head.indexOf('status')
    def iReal = head.indexOf('realtime')
    def slow = rows.drop(1).collect { line -> line.split('\t', -1) }.findAll { r ->
        (r[iName] ==~ /.*SCAN_(UNIT|LONG) \(.+\)$/) && (r[iStatus] == 'FAILED' || (r[iReal] != '-' && realtimeHours(r[iReal]) >= hours))
    }.collect { r -> r[iName].replaceAll(/^.*SCAN_(UNIT|LONG) \((.+)\)$/, '$2') } as Set
    log.info "Slow folders from run ${runs[-1]} (failed or ${hours} h or more), straight to rhel_long: ${slow ? slow.sort().join(', ') : 'none'}"
    return slow
}

// ---------- Stage 1: scans, tables, Labs/Teams, tally, trend report, splits ----------

workflow SCAN_STAGE {
    // Targets list: label, folder, depth, exclude (may be empty), method, split_deeper (optional: folders
    // of a depth-1 target scanned one level deeper); comments and the header skipped
    targets = channel.fromPath(params.targets)
        .splitCsv(sep: '\t')
        .filter { row -> row[0] && !row[0].startsWith('#') && row[0] != 'label' }
        .map { row ->
            if (row.size() < 5 || !(row[4] in ['find', 'sudo', 'sudo_whole'])) error "Bad line in ${params.targets}: ${row.join(' | ')} (needs label, folder, depth, exclude, method find/sudo/sudo_whole)"
            def split = row.size() > 5 && row[5] ? row[5] : '-'
            if (split != '-' && row[4] == 'sudo_whole') error "Bad line in ${params.targets}: split_deeper is not for sudo_whole targets"
            tuple(row[0], row[1], row[2], row[3] ?: '-', row[4], split)
        }

    // Targets you can list are scanned folder by folder; locked ones in one sudo ls pass
    listed = LIST_TARGET(targets.filter { t -> t[4] != 'sudo_whole' })
    units = listed.units.splitCsv(sep: '\t').map { r -> tuple(r[0], r[1], r[2], r[3], r[4], r[5]) }
    // Known slow folders in their own lane, the rest in the ordinary one: those named in
    // params.long_folders or inside one (a folder scanned as a target of its own, folder by folder), and those that failed or took params.auto_long_hours or more in the last run
    // (the last run's slow folders are worked out once, as a value channel, and added to each unit)
    slow_folders = params.long_folders.tokenize(',')*.trim()
    slow_units = channel.value([slowLastRun()])   // in a list, so combine adds the set as one item
    lanes = units.combine(slow_units).branch { u ->
        slow: slow_folders.any { f -> u[4] == f || u[4].startsWith(f + '/') } || "${u[0]}/${u[1]}/${u[2]}".toString() in u[6]
        usual: true
    }
    unit_done = SCAN_UNIT(lanes.usual.map { u -> u.take(6) }).mix(SCAN_LONG(lanes.slow.map { u -> u.take(6) }))
    other_done = SCAN_OTHER(listed.other)
    whole_done = SCAN_WHOLE(targets.filter { t -> t[4] == 'sudo_whole' }.map { t -> tuple(t[0], t[1]) })

    // Everything after the scans waits for all of them
    scanned = unit_done.mix(other_done, whole_done).collect().map { x -> x.size() }
    recall = RECALL_CHECK(scanned)
    tables = ANALYSE(scanned)
    labs = LABS(tables)
    tally = TALLY(labs)
    TRENDS(tally, recall)

    // The splits the pages are built from: by owner (beside the tables), then by Lab/Team (needs the
    // lab step)
    owners_split = SPLIT_OWNERS(scanned)
    SPLIT_LABS(owners_split, labs)

    // FASTQ database, then the archive-area list the pages compare FASTQs against
    ARCHIVE_LIST(FASTQ_DB(scanned))

    // Copies, then the per-scan estimator summaries and removal lists in batches; the estimator page
    // (needs the lab step's folder view) and the removal packages once every batch has ended
    batches = SCAN_TASKS(COPIES(scanned)).splitCsv(sep: '\t').map { r -> tuple(r[0] as int, r[1] as int, r[2] as long, r[3] == '1') }
    ESTIMATOR(CUBE(batches).collect().ifEmpty([]).map { x -> x.size() }, labs)
    REMOVE_COMBINE(REMOVE(batches).collect().ifEmpty([]).map { x -> x.size() })
}

// ---------- Stage 2: owner and Lab/Team pages, and their index ----------

workflow PAGES_STAGE {
    // Stage 1 of this run must have finished: its splits and lab tables are what the pages read
    def need = ["data/by_owner/${params.run}/owners.tsv", "data/by_lab/${params.run}/labs.tsv",
                "reports/${params.run}/people_by_lab/tables/people_totals.tsv"]
    // (a stub run makes none of them, so it doesn't check)
    if (!workflow.stubRun) need.each { f -> if (!file("${params.storage}/${f}").exists()) error "Stage scan of run ${params.run} has not finished: ${f} not found" }

    // Plan each kind, build every page (very large ones a tab at a time, then their index), then the
    // index of all pages once all are done
    plans = PLAN_PAGES(channel.of('owner', 'lab'))
    pages = plans.splitCsv(sep: '\t').map { r -> tuple(r[0], r[1] as int, r[2] as int, r[3], r[4] as long) }
    whole = pages.filter { p -> p[4] <= params.tab_page_files }
    by_tab = pages.filter { p -> p[4] > params.tab_page_files }
    tabs = PAGE_TABS(by_tab).flatMap { kind, index, name, f ->
        f.readLines().findAll { l -> l }.collect { l -> def t = l.split('\t'); tuple(kind, index, name, t[0], t[1] as int, t[2] as long) } }
    tabs_done = BUILD_TAB(tabs).collect().ifEmpty([]).map { x -> x.size() }
    built = BUILD_PAGE(whole).mix(PAGE_ASSEMBLE(by_tab.combine(tabs_done)))
    done = built.collect().ifEmpty([]).map { x -> x.size() }
    PAGES_INDEX(done)

    // Removal workbooks once the pages are built (they read the owners' file lists), in batches, then
    // collated per Lab/Team
    batches = WORKBOOK_LIST(done).splitText().map { x -> x.trim() }.filter { x -> x }.buffer(size: params.workbook_batch, remainder: true)
    LAB_FOLDERS(WORKBOOKS(batches).collect().ifEmpty([]).map { x -> x.size() })
}
