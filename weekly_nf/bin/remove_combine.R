# Frozen copy for weekly_nf (from scripts/remove_v1/combine.R), unchanged (was combine.R).
# The per-owner "please remove" packages, from the per-scan lists (remove_one.R): for every file owner,
# files_to_remove.csv (one row per file, largest first) and README.txt; and one overview of all owners,
# with the top 20 by data held only on tape. Each extra copy names the copy that stays, chosen as the
# estimator chooses it (../estimator_v2/01_copies.sbatch): same name and exact size, the copy in
# /pipeline is kept if there is one, else the oldest; hard links count once.
#
# Usage: Rscript combine.R RUN STORAGE
# Output: reports/<RUN>/remove_packages/<owner>/{files_to_remove.csv,README.txt},
#         reports/<RUN>/remove_packages/remove_packages_by_owner.tsv
# Reads only tables made from the scan lists; no scanned file is opened, so nothing is recalled.
suppressMessages(library(data.table))
a <- commandArgs(TRUE); if (length(a) != 2) stop("Usage: Rscript combine.R RUN STORAGE")
RUN <- a[1]; ST <- a[2]
E <- file.path(ST, "data", "estimator", RUN)
OUT <- file.path(ST, "reports", RUN, "remove_packages")
dir.create(OUT, showWarnings = FALSE, recursive = TRUE)

# ---- The removable files of every scan ------------------------------------------------------------
fs <- list.files(file.path(E, "remove"), pattern = "[.]rds$", full.names = TRUE)
x <- rbindlist(lapply(fs, readRDS), fill = TRUE)
if (!nrow(x)) stop("no per-scan lists in ", file.path(E, "remove"))
cat(sprintf("%d scans, %s files\n", length(fs), format(nrow(x), big.mark = ",")))

# ---- The copy that stays, for every extra copy (as 01_copies.sbatch chooses it) ----------------------
parts <- list.files(file.path(E, "big_parts"), pattern = "[.]tsv$", full.names = TRUE)
parts <- parts[!grepl("/\\._", parts) & file.size(parts) > 0]
b <- rbindlist(lapply(parts, fread, sep = "\t", quote = "", header = FALSE,
                      col.names = c("target", "group", "unit", "size", "mtime", "inode", "nlinks", "name", "path"),
                      colClasses = list(character = 1:9)))
b <- b[grepl("^[0-9]+(\\.[0-9]+)?$", size)]   # pieces of names holding a line break have no size
b[, `:=`(size = as.numeric(size), mtime = as.numeric(mtime), nlinks = as.numeric(nlinks))]
b <- b[!(nlinks > 1 & duplicated(b[, .(target, inode)]))]
b[, repo := as.integer(target == "pipeline")]
setorder(b, name, size, -repo, mtime)
b[, kept_path := path[1], by = .(name, size)]
b[, kept_mtime := mtime[1], by = .(name, size)]
kept <- b[path != kept_path, .(path, kept_copy = kept_path, kept_copy_date = format(as.POSIXct(kept_mtime, origin = "1970-01-01"), "%Y-%m-%d"))]
rm(b); invisible(gc())
x <- merge(x, kept, by = "path", all.x = TRUE)

# ---- What each row says: kind, reason, where it is, and what to check first ---------------------------
lab <- c(nextflow_work = "Nextflow work folder", cromwell_inputs = "Cromwell pipeline (mostly GATK): call inputs",
         cromwell_execution = "Cromwell pipeline (mostly GATK): call working files", caches_envs = "Cache, temporary or software environment",
         sam = "SAM file", temp_alignment = "Temporary alignment", qc_bam_copy = "Intermediate QC BAM",
         cellranger_internal = "Cell Ranger internal working file")
why <- c(nextflow_work = "Intermediate files of a Nextflow run; the run's results are written elsewhere.",
         cromwell_inputs = "Copies or links of the inputs Cromwell staged for one step; the originals stay.",
         cromwell_execution = "One step's working folder; keep the final outputs if they were not copied out of cromwell-executions/.",
         caches_envs = "Re-created when needed (tool caches, temporary files, conda or R environments, containers).",
         sam = "Uncompressed alignment; a BAM or the FASTQ can stand in for it.",
         temp_alignment = "Alignment in a temporary or intermediate folder.",
         qc_bam_copy = "A BAM from an intermediate QC step: read groups added, or duplicates marked with a later BAM made from it in the same folder.",
         cellranger_internal = "Cell Ranger's internal working files; its outs/ folder holds the results.")
x[, what := fifelse(dup == 1, paste0("Extra copy (", fifelse(category %chin% c("fastq_raw", "fastq_trimmed"), "FASTQ", sub("_", " ", category)), ")"), lab[category])]
x[, reason := fifelse(dup == 1, "The same file (same name and exact size) is stored elsewhere; the copy that stays is given. Name + size is strong evidence, not proof: check before removing.", why[category])]
x[, where := fifelse(startsWith(path, "/pipeline/Archives/") | startsWith(path, "/dawson_mediaflux/"), "Mediaflux", fifelse(stub == 1, "only on tape", "on disk"))]
x[, check_first := trimws(paste(
  fifelse(category %chin% c("nextflow_work", "cromwell_inputs", "cromwell_execution", "temp_alignment") & idle < 0.5,
          "Project folder changed within 6 months: the pipeline may still be running.", ""),
  fifelse(nlinks > 1, sprintf("Hard link (%d links): frees space only when every link is removed.", as.integer(nlinks)), "")))]

# ---- Who the owners are: name, department and account type from the AD snapshot -------------------------
# (the snapshot given as PEOPLE by 01_remove_packages.sbatch, else the run's own)
pp <- fread(Sys.getenv("PEOPLE", file.path(ST, "data", "people", RUN, "people.tsv")), sep = "\t", quote = "")[grepl("owner", key_type)]
pp <- unique(pp[, .(owner = key, name = display_name, department, ad_state, manager = last_recorded_manager)], by = "owner")
ow <- x[, .(files = .N, total_TB = sum(size_bytes) / 1e12,
            on_disk_TB = sum(size_bytes[where == "on disk"]) / 1e12,
            only_on_tape_TB = sum(size_bytes[where == "only on tape"]) / 1e12,
            mediaflux_TB = sum(size_bytes[where == "Mediaflux"]) / 1e12), by = owner]
ow <- merge(ow, pp, by = "owner", all.x = TRUE)
ow[, account := fifelse(is.na(name) | name == "" | grepl("^(root|bioinf|ngs_sequencer|test_user|svc_|Unknown)", owner) | grepl("service|sequencer", name, ignore.case = TRUE),
                        "service, instrument or unknown account", fifelse(ad_state %chin% "current", "person", "person who has left"))]
ow[, folder := gsub("[^A-Za-z0-9._-]", "_", owner)]
setorder(ow, -only_on_tape_TB)
fwrite(ow[, .(owner, name, department, manager, account, files, total_TB = round(total_TB, 2), on_disk_TB = round(on_disk_TB, 2),
              only_on_tape_TB = round(only_on_tape_TB, 2), mediaflux_TB = round(mediaflux_TB, 2), package = folder)],
       file.path(OUT, "remove_packages_by_owner.tsv"), sep = "\t")

# ---- One package per owner: the CSV (largest first) and a README ----------------------------------------
x[, folder := gsub("[^A-Za-z0-9._-]", "_", owner)]
for (o in unique(x$folder)) {
  d <- file.path(OUT, o); dir.create(d, showWarnings = FALSE)
  y <- x[folder == o][order(-size_bytes)]
  fwrite(y[, .(path, size_GB = round(size_bytes / 1e9, 2), size_bytes, last_changed = format(as.POSIXct(mtime_epoch, origin = "1970-01-01"), "%Y-%m-%d"),
               where, what, reason, check_first, links = as.integer(nlinks), kept_copy, kept_copy_date)],
         file.path(d, "files_to_remove.csv"))
  r <- ow[folder == o]
  writeLines(c(
    sprintf("Files suggested for removal - %s%s", r$owner, if (!is.na(r$name) && r$name != "") paste0(" (", r$name, ")") else ""),
    sprintf("From the storage scan of %s. Nothing has been deleted; this is a list to review.", RUN), "",
    sprintf("files_to_remove.csv: %s files, %.2f TB in all - %.2f TB on disk, %.2f TB only on tape, %.2f TB in Mediaflux.",
            format(r$files, big.mark = ","), r$total_TB, r$on_disk_TB, r$only_on_tape_TB, r$mediaflux_TB),
    "One row per file, largest first. Columns: path, size (GB and bytes), last changed, where it is (on disk, only on tape,",
    "Mediaflux), what it is, why it can go, what to check first, number of hard links, and for an extra copy the copy that stays.", "",
    "What the kinds mean:",
    "  Extra copy: the same file (same name and exact size) is stored elsewhere; the copy that stays is in /pipeline if there is",
    "    one, else the oldest. No contents were compared, so check the copy that stays before removing.",
    "  Nextflow work folder / Cromwell pipeline (mostly GATK): intermediate files of finished pipeline runs.",
    "  SAM file, temporary alignment, QC copy of a BAM, Cell Ranger internal file, cache or environment: re-creatable or superseded.", "",
    "Check first: rows whose project changed within 6 months (a pipeline may still be running), and hard links (space is",
    "freed only when every link is removed).", "",
    "Removing a file that is only on tape does not bring it back from tape: delete it, never copy, open or compress it.",
    "Files under 10 MB are not listed; extra copies are listed from 1 GB.",
    if (r$files > 1e6) "This list has more than a million rows, more than Excel opens; use a text editor, R or Python." else NULL),
    file.path(d, "README.txt"))
}

# ---- Owner x kind: names and counts for every kind of removable file ---------------------------------------
# One row per owner and kind (files, TB, and where it is); the log shows the top 10 owners of each kind.
oc <- x[, .(files = .N, TB = sum(size_bytes) / 1e12, on_disk_TB = sum(size_bytes[where == "on disk"]) / 1e12,
            only_on_tape_TB = sum(size_bytes[where == "only on tape"]) / 1e12, mediaflux_TB = sum(size_bytes[where == "Mediaflux"]) / 1e12),
        by = .(owner, what)]
oc <- merge(oc, ow[, .(owner, name, department, manager, account)], by = "owner", all.x = TRUE)
setorder(oc, what, -TB)
fwrite(oc[, .(what, owner, name, department, manager, account, files, TB = round(TB, 3), on_disk_TB = round(on_disk_TB, 3),
              only_on_tape_TB = round(only_on_tape_TB, 3), mediaflux_TB = round(mediaflux_TB, 3))],
       file.path(OUT, "remove_by_owner_and_kind.tsv"), sep = "\t")
cat("\nTop 10 owners of each kind (files, TB; on disk / only on tape):\n")
for (w in unique(oc$what)) {
  t10 <- head(oc[what == w], 10)
  cat(sprintf("\n%s - %s files, %.1f TB in all\n", w, format(sum(oc[what == w]$files), big.mark = ","), sum(oc[what == w]$TB)))
  cat(sprintf("  %-16s %-26s %9s files %8.2f TB  (%.2f / %.2f)\n", t10$owner, substr(fifelse(is.na(t10$name), "", t10$name), 1, 26),
              format(t10$files, big.mark = ","), t10$TB, t10$on_disk_TB, t10$only_on_tape_TB), sep = "")
}

# ---- The top 20 owners by data held only on tape --------------------------------------------------------
top <- head(ow, 20)
cat(sprintf("\nPackages for %d owners in %s\n\nTop 20 owners by data only on tape (TB):\n", nrow(ow), OUT))
print(top[, .(owner, name = fifelse(is.na(name), "", name), account, only_on_tape_TB = round(only_on_tape_TB, 1),
              on_disk_TB = round(on_disk_TB, 1), mediaflux_TB = round(mediaflux_TB, 1))], row.names = FALSE)
cat(sprintf("\nTop 20 together: %.1f TB only on tape, %.1f TB on disk (all owners: %.1f TB on tape, %.1f TB on disk)\n",
            sum(top$only_on_tape_TB), sum(top$on_disk_TB), sum(ow$only_on_tape_TB), sum(ow$on_disk_TB)))
