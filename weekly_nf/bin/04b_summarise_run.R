# Summary tables for one dated run, from the tables 04_analyse.sbatch made. Reads only those tables.
# Usage: Rscript 04b_summarise_run.R ../reports/<YYMMDD>/tables
# Writes, into the same folder (TiB = 2^40 bytes, sizes are file sizes; on_disk = space allocated):
#   by_target.tsv               one row per target: files, size, archived share, jobs and problems
#   by_target_year.tsv          target x year last modified
#   by_target_type.tsv          target x file type (top 40 per target by size, the rest as "(rest)")
#   by_target_size_class.tsv    target x file size class
#   by_target_owner.tsv         target x owner
#   by_unit.tsv                 every scanned folder (project, person, team), largest first
#   by_owner.tsv                every owner across all targets

suppressMessages(library(data.table))
args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 1 || !dir.exists(args[1])) stop("usage: Rscript 04b_summarise_run.R TABLES_DIR")
d <- args[1]
TiB <- 2^40

# The aggregate, sizes as plain numbers (integer64 breaks sums), owner and unit always text
a <- fread(cmd = paste("gzip -dc", shQuote(file.path(d, "aggregate.tsv.gz"))), sep = "\t", quote = "",
           colClasses = list(character = c("target", "group", "unit", "owner", "ext", "size_class"),
                             numeric = c("files", "bytes", "alloc_bytes")), integer64 = "double")
jobs <- fread(file.path(d, "jobs.tsv"), sep = "\t", quote = "", colClasses = "character")
nots <- fread(file.path(d, "not_scanned.tsv"), sep = "\t", quote = "", colClasses = "character")
if (!nrow(a)) stop("the aggregate is empty: no scan has finished yet")

# Shared totals for any grouping: files, TiB, TiB on disk, archived TiB and share
tot <- function(x, by) x[, .(files = sum(files), TiB = round(sum(bytes) / TiB, 4),
                             on_disk_TiB = round(sum(alloc_bytes) / TiB, 4),
                             archived_TiB = round(sum(bytes[stubbed == 1]) / TiB, 4),
                             archived_pct = round(100 * sum(bytes[stubbed == 1]) / max(sum(bytes), 1), 1)), by = by]
w <- function(x, name) fwrite(x, file.path(d, name), sep = "\t")

# Per target, with how the scan jobs went, so a gap in coverage is visible next to the totals
jt <- jobs[, .(jobs = .N, jobs_done = sum(state %in% c("done", "done_with_problems", "empty")),
               jobs_with_problems = sum(state == "done_with_problems"),
               jobs_not_done = sum(!state %in% c("done", "done_with_problems", "empty"))), by = target]
nt <- nots[, .(noted_not_scanned = sum(!grepl("scanned whole", reason))), by = target]
bt <- merge(merge(tot(a, "target"), jt, by = "target", all = TRUE), nt, by = "target", all = TRUE)
bt[is.na(noted_not_scanned), noted_not_scanned := 0L]
setorder(bt, -TiB)
w(bt, "by_target.tsv")

# Target by year, size class and owner
w(setorder(tot(a, c("target", "year")), target, year), "by_target_year.tsv")
w(setorder(tot(a, c("target", "size_class")), target, size_class), "by_target_size_class.tsv")
w(setorder(tot(a, c("target", "owner")), target, -TiB), "by_target_owner.tsv")

# Target by file type: the 40 largest types per target, the rest together
top <-tot(a, c("target", "ext"))[, rank := frank(-TiB, ties.method = "first"), by = target][rank <= 40, .(target, ext)]
a2 <- copy(a); a2[!top, on = c("target", "ext"), ext := "(rest)"]
w(setorder(tot(a2, c("target", "ext")), target, -TiB), "by_target_type.tsv")

# Every scanned folder, with the newest and oldest year of change and its main owner by size
bu <- tot(a, c("target", "group", "unit"))
yr <- a[, .(oldest_year = min(year), newest_year = max(year)), by = .(target, group, unit)]
mo <- a[, .(b = sum(bytes)), by = .(target, group, unit, owner)][order(-b)][, .(main_owner = owner[1]), by = .(target, group, unit)]
bu <- merge(merge(bu, yr, by = c("target", "group", "unit")), mo, by = c("target", "group", "unit"))
w(setorder(bu, -TiB), "by_unit.tsv")

# Every owner across all targets, with how many targets they have data in
bo <- merge(tot(a, "owner"), a[, .(targets = uniqueN(target)), by = owner], by = "owner")
w(setorder(bo, -TiB), "by_owner.tsv")

# Short overview on screen
cat("\nRun overview (", d, ")\n", sep = "")
print(bt[, .(target, files, TiB, archived_pct, jobs, jobs_done, jobs_not_done, noted_not_scanned)], row.names = FALSE)
cat(sprintf("\nTotal: %.0f files, %.1f TiB (%.1f TiB archived)\n", sum(a$files), sum(a$bytes) / TiB, sum(a$bytes[a$stubbed == 1]) / TiB))
