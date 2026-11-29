# Frozen copy for weekly_nf (from scripts/owner_pages_v2/build_tabs.R), unchanged.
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
# Settings from the environment: REPO_FILE (repository list), REGISTER, DIR_MAX, FILE_LIST_MAX.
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

# Read the scan once
t0 <- Sys.time()
s <- read_scan(scan)
cat(sprintf("%s read %s files from %s\n", stamp(), format(nrow(s), big.mark = ","), basename(scan)))

# Very large splits (over LUMP_ABOVE files, default 5 million): files under LUMP_MB (default 1) MB
# are combined per folder and file type, so the build fits in memory. Totals and file counts stay
# exact; the small files' colours become approximate. lumped.txt tells index.html to say so.
lump_above <- as.numeric(Sys.getenv("LUMP_ABOVE", "5000000"))
lump_mb <- as.numeric(Sys.getenv("LUMP_MB", "1"))
dir.create(dest, showWarnings = FALSE, recursive = TRUE)
unlink(file.path(dest, "lumped.txt"))
if (nrow(s) > lump_above) {
  s <- lump_small(s, rules, rules_raw, lump_mb)
  writeLines(sprintf("%s MB\t%s", lump_mb, format(sum(s$n_files[s$inode < 0]), big.mark = ",")), file.path(dest, "lumped.txt"))
  invisible(gc())
  cat(sprintf("%s combined small files\n", stamp()))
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
