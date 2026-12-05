# Frozen copy for weekly_nf (from scripts/owner_pages_v2/build_tabs.R). Added for weekly_nf (5 Dec 2026):
# SPLIT_FILES (the split's files, from the pages list): a split over LUMP_ABOVE is read in pieces with
# its small files combined piece by piece (read_scan_chunked; same rows, less memory); TAB=label builds
# only that tab, reading only its volume's lines, and writes lumped_<label>.txt (02a_build_owner.sh then
# writes index.html in a task of its own). Without them, as before.
# Build every tab of one person's (or Lab/Team's) pages in one R run: the scan is read once,
# then each tab (Total, then one per volume) is classified once and gives both pages.
# Same pages as owner_pages_v1, which ran the frozen builders twice per tab on the whole scan.
#
# Usage, from the frozen scripts folder reports/<RUN>/_build/scripts (02a_build_owner.sbatch does this):
#   Rscript /path/to/build_tabs.R SCAN TABS DEST NAME
#     SCAN  the person's split file (scan format)
#     TABS  tab list: label, root, project_level (tab-separated, with a header)
#     DEST  page folder; each tab goes to DEST/<label>/
#     NAME  name used in summary.tsv ("<NAME> <label>", as in v1)
# Settings from the environment: REPO_FILE (repository list), REGISTER, DIR_MAX, FILE_LIST_MAX,
# SPLIT_FILES, TAB, CHUNK_LINES (lines per piece, default 5 million), LUMP_ABOVE, LUMP_MB.
# Per tab: overview.html, cart.html, cart_files.tsv.gz, summary.tsv, bam_age.tsv, type_rule.tsv, type_year.tsv
# Metadata only: reads the scan file, never the scanned data.

# Load the single-pass library from beside this script (it sources the frozen builders here)
args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 4) stop("Usage: Rscript build_tabs.R SCAN TABS DEST NAME")
scan <- args[1]; tabs_file <- args[2]; dest <- args[3]; name <- args[4]
here <- dirname(normalizePath(sub("^--file=", "", grep("^--file=", commandArgs(), value = TRUE)[1])))
source(file.path(here, "tabs_lib.R"))
for (t in c("storage_report_template.html", "storage_report_prototype_template.html"))
  if (!file.exists(t)) stop("run this from the frozen scripts folder: ", t, " not found")

# Settings and the parts shared by all tabs: rules, repository lists, one time for all pages
repo_file <- Sys.getenv("REPO_FILE", "")
register_file <- Sys.getenv("REGISTER", "../rules/project_register.tsv")
now <- Sys.time()
rules_file <- "../rules/cleanup_rules.yaml"
rules <- load_rules(rules_file)
rules_raw <- yaml::read_yaml(rules_file)
rp <- read_repo(repo_file)
tabs <- fread(tabs_file, sep = "\t", colClasses = list(character = c("label", "root"), integer = "project_level"))
stamp <- function() format(Sys.time(), "%H:%M:%S")

# Very large splits (over LUMP_ABOVE files, default 5 million): files under LUMP_MB (default 1) MB
# are combined per folder and file type, so the build fits in memory. Totals and file counts stay
# exact; the small files' colours become approximate. lumped.txt tells index.html to say so.
lump_above <- as.numeric(Sys.getenv("LUMP_ABOVE", "5000000"))
lump_mb <- as.numeric(Sys.getenv("LUMP_MB", "1"))
split_files <- as.numeric(Sys.getenv("SPLIT_FILES", "0"))
chunk_lines <- as.numeric(Sys.getenv("CHUNK_LINES", "5000000"))
# One tab only (TAB=label): its row of the tab list, and its own lumped note
one_tab <- Sys.getenv("TAB", "")
if (nzchar(one_tab)) {
  tabs <- tabs[label == one_tab]
  if (nrow(tabs) != 1) stop("tab ", one_tab, " is not in ", tabs_file)
}
lumped_file <- file.path(dest, if (nzchar(one_tab)) paste0("lumped_", one_tab, ".txt") else "lumped.txt")
dir.create(dest, showWarnings = FALSE, recursive = TRUE)
unlink(lumped_file)
t0 <- Sys.time()
if (nzchar(one_tab) || split_files > lump_above) {
  # Read in pieces, only the tab's volume for one tab, combining small files piece by piece when the
  # whole split is over LUMP_ABOVE (as the whole-file build below decides it)
  big <- split_files > lump_above
  rt <- if (nzchar(one_tab) && tabs$root[1] != "/") tabs$root[1] else ""
  s <- read_scan_chunked(scan, rt, chunk_lines, lump = big, rules = rules, rules_raw = rules_raw, mb = lump_mb)
  cat(sprintf("%s read %s from %s in pieces%s\n", stamp(), if (nzchar(rt)) rt else "every volume", basename(scan),
              if (big) ", small files combined" else ""))
  if (big) writeLines(sprintf("%s MB\t%s", lump_mb, format(sum(s$n_files[s$inode < 0]), big.mark = ",")), lumped_file)
  invisible(gc())
} else {
  # Read the scan once
  s <- read_scan(scan)
  cat(sprintf("%s read %s files from %s\n", stamp(), format(nrow(s), big.mark = ","), basename(scan)))
  if (nrow(s) > lump_above) {
    s <- lump_small(s, rules, rules_raw, lump_mb)
    writeLines(sprintf("%s MB\t%s", lump_mb, format(sum(s$n_files[s$inode < 0]), big.mark = ",")), lumped_file)
    invisible(gc())
    cat(sprintf("%s combined small files\n", stamp()))
  }
}

# Each tab: classify its files, build the page data once, write both pages, the file list and
# the summary. The tab's data is freed before the next tab, so memory peaks at the Total.
for (i in seq_len(nrow(tabs))) {
  lab <- tabs$label[i]; root <- tabs$root[i]; level <- tabs$project_level[i]
  d <- file.path(dest, lab)
  dir.create(d, showWarnings = FALSE, recursive = TRUE)
  x <- classify_scope(s, root, level, rp, rules, rules_raw, register_file, now)
  cat(sprintf("%s %s: classified %s files\n", stamp(), lab, format(nrow(x$f), big.mark = ",")))
  pd <- page_data(x, level, basename(scan), repo_file, register_file, now)

  # The overview: no cart, so no file list, and its own template and data changes (05b)
  ov <- pd$data
  ov$meta$file_list <- ""
  size_ov <- embed_page(prepare_overview(ov), "storage_report_prototype_template.html", file.path(d, "overview.html"))
  rm(ov)
  # The cart, with the full file list beside it (05)
  list_file <- file.path(d, "cart_files.tsv.gz")
  fwrite(pd$file_list(), list_file, sep = "\t", quote = FALSE, compress = "gzip")
  pd$data$meta$file_list <- basename(list_file)
  size_cart <- embed_page(pd$data, "storage_report_template.html", file.path(d, "cart.html"))
  cat(sprintf("%s %s: wrote overview.html (%.0f KB) and cart.html (%.0f KB): %s files, %d of %d folders, %d projects (%d outside %s left out)\n",
              stamp(), lab, size_ov / 1024, size_cart / 1024, format(pd$n_files, big.mark = ","), pd$n_dirs, pd$n_dirs_all,
              nrow(x$proj), x$n_outside, x$scan_root))
  # Pages over FILE_LIST_MAX files carry only the largest files in the cart (cart fix of 29 Nov)
  if (isTRUE(pd$data$meta$files_partial))
    cat(sprintf("  more than FILE_LIST_MAX (%s) files: the cart lists the %s largest; the full list is beside it\n",
                format(pd$file_max, big.mark = ",", scientific = FALSE), format(pd$data$meta$files_listed, big.mark = ",", scientific = FALSE)))
  if (size_cart > 50 * 1024^2) cat(sprintf("  WARNING: cart.html is %.0f MB and may be slow or fail to open\n", size_cart / 1024^2))

  # The totals for the lab pages (08b)
  write_summary(x, file.path(d, "summary.tsv"), paste(name, lab), now)
  rm(x, pd); invisible(gc())
}
cat(sprintf("%s all %d tab(s) built in %.1f min\n", stamp(), nrow(tabs), as.numeric(difftime(Sys.time(), t0, units = "mins"))))
