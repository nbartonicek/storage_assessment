# weekly_nf: the weekly storage scan

One command a week scans every volume, builds the run's tables, places the data in Labs/Teams,
writes a trend report for you and IT (how much is on **scratch**, **primary** storage and **Mediaflux**,
how much of it is held **only on tape**, per volume and per Lab/Team, and how that changes week to week),
and builds **every person's and every Lab/Team's pages** (overview and cart) with their index.

It is the full scan of run 261118 (`scripts/full_scan_v1`) run by Nextflow: the same scans, rules and
results, but every step in one run that resumes where it stopped. Each share is counted once (shares
mounted twice under /team_folders are left out in one place, the targets list).

**Never recalls anything.** Scans read folder listings and file details only (`find -printf`, or
`sudo ls` / `sudo stat`, which your sudo rule allows without a password). No file is opened, moved or
changed; every later step reads only the scans.

## Run it

In `sinteractive` (never the login node), with r_env active (the jobs inherit it):

```bash
cd /scratch/users/nbartonicek/projects/storage/toolkit/weekly_nf
```
```bash
sbatch run_weekly.sbatch
```

The run is named after today (YYMMDD). `sbatch run_weekly.sbatch 261206` names it; giving the same
name again carries on a run that stopped. The log is `data/scans/logs/weekly_nf_<job>.log`.

Before the first real run, two checks:

1. **Stub run**: every step only says what it would do; nothing is scanned.
   ```bash
   sbatch run_weekly.sbatch 261129_stub STUB=1
   ```
2. **Small real run** on a test targets list (a few small folders, one of each method), kept apart as
   a test run (test runs only appear in test reports):
   ```bash
   sbatch run_weekly.sbatch 261129_test TARGETS=../../data/lists/weekly_targets_test.tsv
   ```

Settings after the run name: `TARGETS=` (default `data/lists/weekly_targets.tsv`), `PEOPLE=` (default:
the newest AD snapshot, `data/people/<RUN>/people.tsv`), `STUB=1`. Load and limits are in
`nextflow.config` (`throttle` = folder scans at once, 6; `long_throttle` = scans of `long_folders` at
once, 2, in their own lane); `THROTTLE=` and `LONG_THROTTLE=` change them for one run.

## What it does

| Step | Process | Per | From the full scan |
|---|---|---|---|
| 1 | `LIST_TARGET`: list a target's folders, fix the lists for the run | target | `01_scan_jobs.sh` listing |
| 2 | `SCAN_UNIT`: scan one folder (find, or sudo ls), at most `throttle` (6) at once; `SCAN_LONG`: the same for `long_folders`, on rhel_long, at most `long_throttle` (2) at once | folder | `01a` + `01b` |
| 3 | `SCAN_OTHER`: loose files and odd-named folders | target | `01c` |
| 4 | `SCAN_WHOLE`: a target locked to you, one sudo ls pass | target | `02a` |
| 5 | `RECALL_CHECK`: re-stat archived files, to show nothing was recalled | run | `03` |
| 6 | `ANALYSE`: aggregate every scan once, run tables | run | `04`, `04a`, `04b` |
| 7 | `LABS`: owners to Labs/Teams with the AD snapshot | run | `scripts/users/collate_storage_by_lab.py` |
| 8 | `TALLY`: scratch / primary / Mediaflux / only on tape, per volume and Lab/Team | run | new |
| 9 | `TRENDS`: the report, across all weekly runs | all runs | new |
| 10 | `SPLIT_OWNERS`: every scan line into one file per owner | run | `owner_pages_v1/01_split_by_owner` |
| 11 | `SPLIT_LABS`: the same files per Lab/Team (Core Bioinformatics files to the lab whose folder holds them) | run | `lab_pages_v1/01_split_by_lab` |
| 12 | `PLAN_PAGES`: the pages to build and each one's memory; the run's frozen builders into `reports/<RUN>/_build` | owner, lab | `owner_pages_v2/02_*_pages` prepare |
| 13 | `BUILD_PAGE`: one person's or Lab/Team's pages, Total and one tab per volume | page | `owner_pages_v2` (`02a`, `build_tabs.R`) |
| 14 | `PAGES_INDEX`: the lab step again (now with each page's colours), then the index of all pages | run | `lab_pages_v1/03_index.Rmd` |

How each target is scanned is the `method` column of `data/lists/weekly_targets.tsv`: `find` (you can
read it), `sudo` (top folder listable, folders in it locked: /scratch, /home) or `sudo_whole` (top folder
locked: the Oshlack, Stacker and Trigos folders and the Dawson Mediaflux area).

A folder scan that fails gets one more try on `rhel_long`; if that fails too, the run carries on and the
folder shows as not done in the report (Table 2), as in the full scan.

## Where things go

| What | Where |
|---|---|
| Scans | `data/scans/<RUN>/<target>/` (as before) |
| Run tables | `reports/<RUN>/tables/` (as before, plus `by_lab_area.tsv`) |
| Weekly tally | `reports/<RUN>/weekly/tally_volume.tsv`, `tally_lab.tsv`, `ad_snapshot.txt` |
| Trend report | `reports/weekly/storage_weekly_<RUN>.html` |
| Splits by owner, by Lab/Team | `data/by_owner/<RUN>/`, `data/by_lab/<RUN>/` |
| Pages | `reports/<RUN>/owner_pages/<owner>/`, `reports/<RUN>/lab_pages/<lab>/`; index `reports/<RUN>/owner_pages/index.html` |
| Nextflow's work, logs, timeline | `data/nf_work/` (`logs/<RUN>/`) |

## Notes

- **Tiers**: scratch = /scratch; Mediaflux = /dawson_mediaflux; primary = every other volume. Tape is the
  part of each tier held only on tape (files of 64 KiB or more with under 10 % on disk).
- **AD snapshot**: making one needs your Windows password, so the pipeline uses the newest one and
  never makes one. Refresh it every month or so with `scripts/users/map_users_to_leaders.py`; owners it
  doesn't know go to the unassigned groups (shown in the report, nothing is dropped).
- **Run 261118 as the first point**: its `by_lab_area.tsv` (22 Nov) was made before the double-mount fix,
  so it would count those shares twice. Rerun `collate_storage_by_lab.py 261118` first, then
  `Rscript bin/weekly_tally.R <storage> 261118`.
- `bin/` holds frozen copies of the full-scan, split and v2 page scripts; each says where it came from.
  Only how they find the storage folder (`STORAGE`, set by the pipeline) and each other changed (and the
  splits also leave out `resume/` pieces, as the tables do). `list_target.sh`, `scan_unit.sh`,
  `plan_pages.sh`, `weekly_tally.R` and `assets/weekly_trends.Rmd` are new.
- `physical_sciences` is in the targets list but was not scanned in run 261118; if its top folder is
  locked to you, the listing step stops with that message: change its method to `sudo_whole`.
- **Pages** use the owner_pages_v2 builder (one R run per page; files under 1 MB combined for splits over
  5 million files), with the pipeline's frozen builders and rules (`builders/`, rules 0.7.1), copied into
  each run's `reports/<RUN>/_build` once. Memory per page as v2 plans it (16 to 256 GB for run 261118's
  853 pages; `page_max_gb` leaves bigger ones out and names them); over 64 GB go to `rhel_long`. A page
  that fails gets one more try with twice the memory, then is left with `build_error.txt` in its folder.
- The report names Labs and Teams (internal). Not yet in the pipeline: the copies, tape-share and
  removal-package steps.

## Changes of 5 Dec 2026

- **Two stages**, each its own Slurm job with 3 days: `scan` (scans to tables, trend report, splits,
  FASTQ database, archive list, copies, estimator page, removal packages), then `pages` (pages, index,
  removal workbooks, per-Lab/Team folders). `sbatch run_weekly.sbatch` runs scan and submits pages;
  `STAGE=pages` or `STAGE=scan` runs one. Launch folders `data/nf_work/scan`, `data/nf_work/pages`.
- **rhel_long at once** for `long_folders` (`/pipeline/Archives`), pages over `long_page_files` (15 M),
  and every second try.
- **split_deeper** column in the targets list: `pathology` scans `NGS` folder by folder.
- **Mediaflux**: links `ls` can't read go to `not_scanned.tsv` instead of stopping the scan.
- **awk** runs with `LC_ALL=C` throughout `bin/`.
- **Very large pages**: splits over 5 M files are read in pieces (`read_scan_chunked`, same rows);
  pages over `tab_page_files` (40 M) are built a tab at a time, then their index.
- **Removal workbooks**: every owner with a package gets `reports/<RUN>/remove_workbooks/<Name>_removals_<RUN>.xlsx`;
  `reports/<RUN>/remove_packages_by_lab/<lab>/` holds each Lab/Team's workbooks (people database `lab_team`;
  `no_lab_team`, `not_in_people_db`) with `<lab>_overview_<RUN>.tsv`, plus `<lab>.zip` and `labs_<RUN>.tsv`.
  Settings `PEOPLE_DB=` (default `data/people_db/people.tsv`) and `PYTHON=` (needs openpyxl).
- Fixed in the copies step (`bin/copies.sh`): `resume/` pieces are no longer read twice (they made files
  look like copies of themselves). The live `scripts/estimator_v2/01_copies.sbatch` still has this bug.
