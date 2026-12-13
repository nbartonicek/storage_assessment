# Weekly tally for one run: how much is on scratch, primary storage and Mediaflux, and how much of it
# is held only on tape, per volume and per Lab/Team. Reads only the run's tables, never the scanned
# folders, so nothing can be recalled.
#
# Usage: Rscript weekly_tally.R STORAGE RUN
# Reads:  reports/<RUN>/tables/by_target.tsv      (04_analyse.sh: one row per volume, with scan coverage)
#         reports/<RUN>/tables/by_lab_area.tsv    (collate_storage_by_lab.py: Lab/Team x volume)
# Writes: reports/<RUN>/weekly/tally_volume.tsv   one row per volume
#         reports/<RUN>/weekly/tally_lab.tsv      one row per Lab/Team and tier
# Sizes in TiB (2^40 bytes) of file size (real size); on_disk = space allocated; only_on_tape = files of
# 64 KiB or more with under 10 % on disk (archived stubs), as everywhere else in the project.

suppressMessages(library(data.table))
args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 2) stop("usage: Rscript weekly_tally.R STORAGE RUN")
storage <- args[1]; run <- args[2]
if (!grepl("^[0-9]{6}(_[A-Za-z0-9]+)?$", run)) stop("RUN must be YYMMDD or YYMMDD_name, got: ", run)
tables <- file.path(storage, "reports", run, "tables")
out <- file.path(storage, "reports", run, "weekly")
for (f in c("by_target.tsv", "by_lab_area.tsv")) if (!file.exists(file.path(tables, f))) stop("missing: ", file.path(tables, f))
dir.create(out, showWarnings = FALSE, recursive = TRUE)

# The run's date from its name (YYMMDD), for plotting runs over time
run_date <- as.Date(substr(run, 1, 6), format = "%y%m%d")
if (is.na(run_date)) stop("RUN does not start with a date (YYMMDD): ", run)

# Storage tier of each volume, as agreed for the weekly report: /scratch is scratch, the Dawson
# Mediaflux area is Mediaflux, every other volume is primary storage. Tape is not a tier of its own:
# it is the share of each tier held only on tape (only_on_tape_TiB).
tier_of <- function(target) fifelse(target == "scratch", "scratch", fifelse(target == "dawson_mediaflux", "mediaflux", "primary"))

# Per volume: size, on disk, only on tape, and how complete the scan was (a volume whose scan had
# folders not done would show a false drop, so coverage travels with every number)
bt <- fread(file.path(tables, "by_target.tsv"), sep = "\t")
need <- c("target", "files", "TiB", "on_disk_TiB", "archived_TiB", "jobs", "jobs_done", "jobs_not_done", "noted_not_scanned")
if (length(miss <- setdiff(need, names(bt)))) stop("by_target.tsv lacks: ", paste(miss, collapse = ", "))
vol <- bt[, .(run, run_date, target, tier = tier_of(target), files, TiB, on_disk_TiB, only_on_tape_TiB = archived_TiB,
              jobs, jobs_done, jobs_not_done, noted_not_scanned)]
# A volume whose scans found no files (e.g. /media) has no size columns in by_target.tsv: it holds 0
for (k in c("files", "TiB", "on_disk_TiB", "only_on_tape_TiB")) set(vol, which(is.na(vol[[k]])), k, 0)
# A target labelled <volume>__<part> is a big folder of that volume scanned as a target of its own
# (pathology__samples = /pathology/NGS/Samples): it counts to its volume, so the volume keeps one row
# across runs and shows no false drop the week it was split off
nums <- c("files", "TiB", "on_disk_TiB", "only_on_tape_TiB", "jobs", "jobs_done", "jobs_not_done", "noted_not_scanned")
vol[, target := sub("__.*$", "", target)]
vol <- vol[, lapply(.SD, function(x) sum(as.numeric(x), na.rm = TRUE)), by = .(run, run_date, target, tier), .SDcols = nums]
setorder(vol, tier, -TiB)
fwrite(vol, file.path(out, "tally_volume.tsv"), sep = "\t")

# Per Lab/Team and tier, from the owner of each file (collate_storage_by_lab.py). Owners the AD snapshot
# doesn't know are in that script's own unplaced groups, so nothing is dropped.
bl <- fread(file.path(tables, "by_lab_area.tsv"), sep = "\t")
need <- c("lab", "target", "files", "bytes", "archived_TiB")
if (length(miss <- setdiff(need, names(bl)))) stop("by_lab_area.tsv lacks: ", paste(miss, collapse = ", "))
lab <- bl[, .(files = sum(files), TiB = round(sum(as.numeric(bytes)) / 2^40, 4), only_on_tape_TiB = round(sum(archived_TiB), 4)),
          by = .(lab, tier = tier_of(target))]
lab[, `:=`(run = run, run_date = run_date)]
setcolorder(lab, c("run", "run_date", "lab", "tier"))
setorder(lab, -TiB)
fwrite(lab, file.path(out, "tally_lab.tsv"), sep = "\t")

# The two tables must add up to the same total (the lab table is built from the same files)
d <- abs(sum(vol$TiB) - sum(lab$TiB)) / max(sum(vol$TiB), 1e-9)
cat(sprintf("Run %s: %.1f TiB in %d volumes (scratch %.1f, primary %.1f, Mediaflux %.1f; only on tape %.1f); %d Lab/Team rows\n",
            run, sum(vol$TiB), nrow(vol), sum(vol[tier == "scratch", TiB]), sum(vol[tier == "primary", TiB]),
            sum(vol[tier == "mediaflux", TiB]), sum(vol$only_on_tape_TiB), nrow(lab)))
if (d > 0.001) warning(sprintf("volume and Lab/Team totals differ by %.2f %%: check by_lab_area.tsv against by_target.tsv", 100 * d))
