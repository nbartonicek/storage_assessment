# Frozen copy for weekly_nf (from scripts/fastq_v1/01b_fastq_summary.R), unchanged.
#!/usr/bin/env Rscript
# Summary tables for the FASTQ duplicates report (fastq_duplicates.Rmd), from the run's FASTQ
# database. All the heavy work happens here, so the report only reads small tables and plots.
# Run as the last step of 01_fastq_db.sbatch; can also be run on its own (R loaded: mamba activate r_env):
#   Rscript 01b_fastq_summary.R <storage>/data/fastq/<RUN>
# Reads:  data/fastq/<RUN>/fastq_files.tsv.gz
# Writes: data/fastq/<RUN>/summary/  (bytes are file sizes; a "duplicate" is any copy that is not the copy to keep)
#   counts.tsv          measure, value: files_raw, repeated_path_rows (should be 0), dup_mount_entries, files, distinct, runs_cutoff_epoch
#   volume_status.tsv   volume, status, files, bytes
#   flows.tsv           kept_volume, volume, files, bytes      (duplicates on another volume than their copy to keep)
#   folders.tsv         folder, kept_volume, files, bytes      (duplicates by folder directly under a volume)
#   pipeline_pairs.tsv  keep, dup, expected, files, bytes      (copies in /pipeline kept in /pipeline, by 3-level folder; expected = Runs/ copy under 6 months)
#   owner_extra.tsv     owner, volume, kept_volume, files, bytes (duplicates by owner)
#   owner_totals.tsv    owner, files, bytes, extra_bytes, recent_bytes (all FASTQ by owner, duplicates that could go, expected Runs/ copies)
#   duplicate_examples.tsv  the 5 largest duplicates of each /pipeline folder pair (category "pipeline")
#                       and of each owner x volume (category "owner"), each with its copy to keep:
#                       category, keep, dup, owner, volume, name, size_bytes, path, mtime_epoch,
#                       kept_volume, kept_path, kept_mtime
#   duplicates_all.tsv.gz   every duplicate with its copy to keep: owner, volume, name, size_bytes, path,
#                       mtime_epoch, kept_volume, kept_path, kept_mtime
# Expected Runs/ copies (under 6 months before the scan, copy to keep in Archives/; RCF removes Runs/ after
# 6 months) have their own status in volume_status and are kept apart in pipeline_pairs and owner_totals;
# flows, folders, owner_extra, the examples and duplicates_all hold only the duplicates that could go.
#
# Rules (unchanged from the report): same FASTQ = same name and same size. /team_folders/<x> is left
# out when /<x> is also scanned (same share mounted twice). Hard links count once per volume. The
# copy to keep is on /pipeline (repository; /pipeline/Archives before the rest, e.g. Runs) if there is one,
# else /dawson_mediaflux, else /home,
# else the oldest (the oldest also among several copies on the chosen volume); every other
# copy is a duplicate.

suppressPackageStartupMessages(library(data.table))
msg <- function(...) message(format(Sys.time(), "%H:%M"), " ", ...)

# Arguments: the run's FASTQ folder; the summaries go into its summary/ subfolder
args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 1) stop("Usage: Rscript 01b_fastq_summary.R <storage>/data/fastq/<RUN>")
OUT <- args[1]
DB <- file.path(OUT, "fastq_files.tsv.gz")
if (!file.exists(DB)) stop("not found: ", DB)
SUM <- file.path(OUT, "summary")
dir.create(SUM, showWarnings = FALSE)

# Status labels, as shown in the report
S_ONLY  <- "Only copy anywhere"
S_KEEP  <- "Has duplicates: this is the copy to keep"
S_SAME  <- "Duplicate of a copy kept on the same volume"
S_OTHER <- "Duplicate of a copy kept on another volume"
S_RECENT <- "Expected for now: Runs/ copy under 6 months (removed by RCF)"

# The FASTQ database: one row per FASTQ file in the scan
msg("reading ", DB)
fq <- fread(cmd = paste("gzip -dc", shQuote(DB)), sep = "\t", quote = "",
            colClasses = list(character = c("target", "group", "unit", "owner", "name", "path", "inode"),
                              numeric = c("size_bytes", "mtime_epoch", "nlinks")))
n_raw <- nrow(fq)
msg(format(n_raw, big.mark = ","), " rows")

# Safety net: a path listed more than once comes from overlapping scans, not a real copy. 01_fastq_db
# should never write such rows; if it does, keep one and say so in the log and in counts.tsv
rep_path <- duplicated(fq$path)
n_rep_path <- sum(rep_path)
if (n_rep_path > 0) {
  message("WARNING: ", n_rep_path, " rows repeat a path already listed (overlapping scans); counted once")
  fq <- fq[!rep_path]
}
rm(rep_path)

# The same share mounted twice (/oshlack_lab and /team_folders/oshlack_lab) is one copy:
# a /team_folders/<x> folder is left out when the share /<x> is also in the scan
dm <- fq$target == "team_folders" & fq$unit %in% unique(fq$target)
n_dup_mount <- sum(dm)
fq <- fq[!dm]
rm(dm)

# Hard links are one file on disk: keep one entry per inode within a volume; inode and links are not needed after this
fq <- fq[!(nlinks > 1 & duplicated(fq, by = c("target", "inode")))]
fq[, c("inode", "nlinks") := NULL]

# Volume, in plain words; /scratch split into users and teams
fq[, volume := fifelse(target == "scratch", paste0("/scratch/", group),
               fifelse(target == "pipeline", "/pipeline (repository)", paste0("/", target)))]

# Folder three levels below / for /pipeline files (e.g. /pipeline/Runs/NovaSeqX_AGRF), for the pipeline pairs.
# Full paths are kept for the example files (duplicate_examples.tsv)
fq[, pdir := NA_character_]
fq[target == "pipeline", pdir := sub("^(/[^/]+/[^/]+/[^/]+).*$", "\\1", path)]

# Which copy to keep, in this order of volumes: the repository (/pipeline), then Dawson's Mediaflux
# backup, then /home; on any other volume, or several copies on the same one, the oldest
KEEP_ORDER <- c("/pipeline (repository)", "/dawson_mediaflux", "/home")
fq[, keep_rank := 2L * match(volume, KEEP_ORDER, nomatch = length(KEEP_ORDER) + 1L)]
# Within /pipeline, the repository copy in /pipeline/Archives comes before any other (e.g. /pipeline/Runs)
fq[target == "pipeline" & startsWith(path, "/pipeline/Archives/"), keep_rank := keep_rank - 1L]
# Sort so each FASTQ (name + size) is one block, with the copy to keep first
setorder(fq, name, size_bytes, keep_rank, mtime_epoch)

# One number per FASTQ (consecutive rows with the same name + size), its first row = the copy to keep,
# and how many copies it has. Vectorised: no per-group R code, which is what made the report slow
msg("finding copies")
fq[, grp := rleid(name, size_bytes)]
first <- which(!duplicated(fq$grp))
n_copies <- tabulate(fq$grp)
fq[, kept := FALSE]
fq[first, kept := TRUE]
fq[, copies := n_copies[grp]]
fq[, kept_volume := volume[first][grp]]
fq[, kept_pdir := pdir[first][grp]]
fq[, kept_path := path[first][grp]]
fq[, kept_mtime := mtime_epoch[first][grp]]
n_distinct <- length(first)
rm(first, n_copies)

# Status of every file
fq[, status := fifelse(copies == 1L, S_ONLY,
               fifelse(kept, S_KEEP, fifelse(volume == kept_volume, S_SAME, S_OTHER)))]

# Runs/ copies that are expected for now: RCF copies the fastqs to /pipeline/Archives at demux and removes
# /pipeline/Runs after 6 months. A Runs/ copy whose copy to keep is in Archives/ and whose modification time
# (= demux) is within the 6 months before the scan date (from the run name, YYMMDD) is counted apart
RUN <- basename(normalizePath(OUT))
scan_date <- as.Date(substr(RUN, 1, 6), format = "%y%m%d")
if (is.na(scan_date)) stop("cannot read the scan date (YYMMDD) from the run name: ", RUN)
cutoff <- seq(scan_date, by = "-6 months", length.out = 2)[2]
cutoff_epoch <- as.numeric(as.POSIXct(paste(cutoff, "00:00:00"), tz = "Australia/Melbourne"))
fq[kept == FALSE & target == "pipeline" & startsWith(path, "/pipeline/Runs/") &
     startsWith(kept_path, "/pipeline/Archives/") & mtime_epoch >= cutoff_epoch, status := S_RECENT]
msg("Runs/ copies newer than ", cutoff, " (expected, removed by RCF after 6 months): ",
    format(fq[status == S_RECENT, .N], big.mark = ","))

# The summaries
msg("summarising")
counts <- data.table(measure = c("files_raw", "repeated_path_rows", "dup_mount_entries", "files", "distinct", "runs_cutoff_epoch"),
                     value = c(n_raw, n_rep_path, n_dup_mount, nrow(fq), n_distinct, cutoff_epoch))
volume_status <- fq[, .(files = .N, bytes = sum(size_bytes)), by = .(volume, status)]
# Per owner: all FASTQ, duplicates that could go, and expected Runs/ copies
owner_totals <- fq[, .(files = .N, bytes = sum(size_bytes),
                       extra_bytes = sum(size_bytes[!kept & status != S_RECENT]),
                       recent_bytes = sum(size_bytes[status == S_RECENT])), by = owner]

# Copies that are not the copy to keep. /pipeline folder pairs keep the expected Runs/ copies apart
# (column expected); every other table and list holds only the duplicates that could go
extra <- fq[kept == FALSE]
rm(fq)
pipeline_pairs <- extra[target == "pipeline" & kept_volume == "/pipeline (repository)",
                        .(files = .N, bytes = sum(size_bytes)),
                        by = .(keep = kept_pdir, dup = pdir, expected = status == S_RECENT)]
extra <- extra[status != S_RECENT]
flows <- extra[volume != kept_volume, .(files = .N, bytes = sum(size_bytes)), by = .(kept_volume, volume)]
extra[, folder := fifelse(unit == "_other", volume, paste0(volume, "/", unit))]
folders <- extra[, .(files = .N, bytes = sum(size_bytes)), by = .(folder, kept_volume)]
owner_extra <- extra[, .(files = .N, bytes = sum(size_bytes)), by = .(owner, volume, kept_volume)]

# Every duplicate with its copy to keep, for the report's full per-person lists (gzipped; about 0.8 M rows)
dup_all <- extra[, .(owner, volume, name, size_bytes, path, mtime_epoch, kept_volume, kept_path, kept_mtime)]

# Example files for the report's Excel export: the 5 largest duplicates of each /pipeline folder pair and
# of each owner x volume, each with its copy to keep (ties broken by path, so the choice is repeatable)
setorder(extra, -size_bytes, path)
ex_cols <- c("name", "size_bytes", "path", "mtime_epoch", "kept_volume", "kept_path", "kept_mtime")
ex_pipe <- extra[target == "pipeline" & kept_volume == "/pipeline (repository)",
                 head(.SD, 5), by = .(keep = kept_pdir, dup = pdir), .SDcols = c("owner", "volume", ex_cols)]
ex_pipe[, category := "pipeline"]
ex_owner <- extra[, head(.SD, 5), by = .(owner, volume), .SDcols = ex_cols]
ex_owner[, `:=`(category = "owner", keep = NA_character_, dup = NA_character_)]
duplicate_examples <- rbind(ex_pipe, ex_owner, use.names = TRUE)
setcolorder(duplicate_examples, c("category", "keep", "dup", "owner", "volume", ex_cols))
rm(ex_pipe, ex_owner)

# Write each table to .tmp first, then put all of them in place, so the report never reads a half-written set
tabs <- list(counts = counts, volume_status = volume_status, flows = flows, folders = folders,
             pipeline_pairs = pipeline_pairs, owner_extra = owner_extra, owner_totals = owner_totals,
             duplicate_examples = duplicate_examples)
for (n in names(tabs)) fwrite(tabs[[n]], file.path(SUM, paste0(n, ".tsv.tmp")), sep = "\t", quote = FALSE, scipen = 100)
fwrite(dup_all, file.path(SUM, "duplicates_all.tsv.gz.tmp"), sep = "\t", quote = FALSE, scipen = 100, compress = "gzip")
for (n in names(tabs)) file.rename(file.path(SUM, paste0(n, ".tsv.tmp")), file.path(SUM, paste0(n, ".tsv")))
file.rename(file.path(SUM, "duplicates_all.tsv.gz.tmp"), file.path(SUM, "duplicates_all.tsv.gz"))
msg("done: ", format(nrow(extra), big.mark = ","), " duplicates of ", format(counts[measure == "files", value], big.mark = ","),
    " FASTQ files; summaries in ", SUM)
