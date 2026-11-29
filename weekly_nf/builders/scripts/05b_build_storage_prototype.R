# Build the prototype storage report: the same data as 05_build_storage_report.R, on a
# tabbed page for storage visibility and review priorities, with no cart or file list.
#
# Usage (from the scripts folder):
#   Rscript 05b_build_storage_prototype.R SCAN_ROOT SCAN [SCAN ...]
# Takes the same settings as script 05, except that the template is fixed and
# OUT defaults to ../reports/storage_report_prototype.html.
# Metadata only: reads the scan files, never the scanned data.

# Choose the prototype's template and default output page
Sys.setenv(TEMPLATE = "storage_report_prototype_template.html")
# No full file list beside the overview: it has no cart (the cart page writes the list)
Sys.setenv(WRITE_FILE_LIST = "0")
if (!nzchar(Sys.getenv("OUT"))) Sys.setenv(OUT = "../reports/storage_report_prototype.html")

# Leave out the category and status descriptions: the page doesn't show them,
# and they are written for the cleanup rules rather than for this report
prepare_page_data <- function(data) {
  data$categories <- lapply(data$categories, function(x) x[c("id", "label")])
  data$statuses <- lapply(data$statuses, function(x) x[setdiff(names(x), "description")])
  data
}

# Everything else is the same as the main report
source("05_build_storage_report.R")
