# Frozen copy for weekly_nf (from scripts/estimator_v2/03_build.R); only how it finds the storage folder
# and the template changed (both given).  Usage: Rscript estimator_build.R RUN STORAGE TEMPLATE
# Estimator, step 3: combine the per-scan summaries (step 2) into the page's data and write the page.
#   data/estimator/<RUN>/data.json
#   reports/<RUN>/estimator/storage_removal_estimator.html   (estimator_template.html with the data in)
# Each summary row gets its volume and the Lab/Team of its files under the folder view of the
# people-by-lab report (Core Bioinformatics files count to the lab whose folder holds them), from
# reports/<RUN>/people_by_lab/tables/folder_view_owner_unit.tsv. Run the people-by-lab collation for
# the same run first.
#
# Usage, from this folder (scripts/estimator_v2), on the cluster (r_env) or on the Mac through the share:
#   Rscript 03_build.R RUN
# Reads only small summary tables; nothing is recalled.
suppressMessages({ library(data.table); library(jsonlite) })
a <- commandArgs(TRUE); run <- a[1]
if (length(a) != 3 || !grepl("^[0-9]{6}(_[A-Za-z0-9]+)?$", run)) stop("Usage: Rscript estimator_build.R RUN STORAGE TEMPLATE")
# The storage folder and the page template are given (the pipeline's assets/estimator_template.html)
storage <- normalizePath(a[2]); template <- a[3]
if (!file.exists(template)) stop("not found: ", template)
est <- file.path(storage, "data", "estimator", run)
map_file <- file.path(storage, "reports", run, "people_by_lab", "tables", "folder_view_owner_unit.tsv")
for (f in c(file.path(est, "cube"), map_file)) if (!file.exists(f)) stop("not found: ", f)

# All per-scan summaries
parts <- Sys.glob(file.path(est, "cube", "*.rds"))
x <- rbindlist(lapply(parts, readRDS), fill = TRUE)
if (!nrow(x)) stop("no summaries in ", file.path(est, "cube"))
small <- rbindlist(lapply(Sys.glob(file.path(est, "cube", "*.small")), function(f)
  tryCatch(fread(f, header = FALSE, col.names = c("n", "b")), error = function(e) NULL)))
tasks <- fread(file.path(est, "cube_tasks.tsv"), header = FALSE, sep = "\t")
cat(sprintf("%d of %d scans summarised\n", length(parts), nrow(tasks)))

# Volume, in plain words, as in the FASTQ report
x[, volume := fifelse(target == "scratch", paste0("/scratch/", group),
              fifelse(target == "pipeline", "/pipeline (repository)", paste0("/", target)))]

# Lab/Team of each owner's files in each folder (folder view); owners not in the table: Unassigned
lab <- fread(map_file, sep = "\t", colClasses = "character")
x <- merge(x, lab, by = c("owner", "target", "group", "unit"), all.x = TRUE)
# Data without a Lab/Team comes labelled by the collation: "Unassigned (service accounts)" (made by
# RCF and the cores: bioinf, the sequencer, robots) or "Orphaned (no group leader)" (people who can't
# be placed). An owner missing from the table counts as orphaned.
UNPLACED <- c("Unassigned (service accounts)", "Orphaned (no group leader)")
x[is.na(lab) | lab == "", lab := UNPLACED[2]]

# Compact table for the page: volume, Lab/Team, category, origin, age band, idle band, copy, GB
cats <- sort(unique(x$category))
origins <- c("public_download", "mouse", "human_cell_line", "likely_patient", "human_unlabelled", "unknown")
vols <- x[, .(b = sum(b)), by = volume][order(-b), volume]
# Labs/Teams alphabetically (easier to find in the menu), the two groups without one at the end
labs <- unique(x$lab)
named <- setdiff(labs, UNPLACED)
labs <- c(named[order(tolower(named))], intersect(UNPLACED, labs))
y <- x[, .(gb = round(sum(b) / 1e9, 2)), by = .(volume, lab, category, origin, ab, ib, dup)][gb > 0]

# Default human and patient shares, from files whose path names say what they are
o <- x[, .(TB = sum(b) / 1e12), by = origin]
g <- function(k) o[origin == k, sum(TB)]
hum <- g("likely_patient") + g("human_cell_line") + g("human_unlabelled")
out <- list(
  cats = cats, origins = origins, vols = vols, labs = labs,
  rows = as.matrix(y[, .(match(volume, vols) - 1L, match(lab, labs) - 1L, match(category, cats) - 1L,
                         match(origin, origins) - 1L, ab, ib, dup, gb)]),
  human_share = round(hum / (hum + g("mouse")), 2),
  patient_share = round(g("likely_patient") / (g("likely_patient") + g("human_cell_line")), 2),
  people = uniqueN(x$owner), run = run, built = format(Sys.Date(), "%d %B %Y"),
  scans = length(parts), small_tb = round(sum(small$b) / 1e12, 1), small_files = sum(small$n))
dir.create(est, showWarnings = FALSE, recursive = TRUE)
json <- toJSON(out, digits = NA, auto_unbox = TRUE)
writeLines(json, file.path(est, "data.json"))

# The page: the template with the data in place of __DATA__ ("</" escaped so no name ends the script)
page <- readLines(template, warn = FALSE)
slot <- grep("__DATA__", page, fixed = TRUE)
if (length(slot) != 1) stop("the template must contain __DATA__ exactly once")
page[slot] <- sub("__DATA__", gsub("</", "<\\/", json, fixed = TRUE), page[slot], fixed = TRUE)
dest <- file.path(storage, "reports", run, "estimator", "storage_removal_estimator.html")
dir.create(dirname(dest), showWarnings = FALSE, recursive = TRUE)
writeLines(page, dest)
cat(sprintf("%d rows, %d volumes, %d Labs/Teams, %d owners, %.0f TB (+%.1f TB under 10 MB)\nWrote %s\n",
            nrow(y), length(vols), length(labs), out$people, sum(y$gb) / 1000, out$small_tb, dest))
