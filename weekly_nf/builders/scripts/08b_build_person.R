# Build one person's report with the prototype builder, then write that person's totals
# for the lab overview. Called by 08b_build_johnstone.sbatch.
#
# Usage (from the scripts folder):
#   OUT=report.html SUMMARY_OUT=summary.tsv REPO_FILE=list.tsv.gz Rscript 08b_build_person.R FOLDER SCAN
# Metadata only: reads the scan file, never the scanned data.

# Stop before the long build if the summary has nowhere to go
summary_out <- Sys.getenv("SUMMARY_OUT")
if (!nzchar(summary_out)) stop("set SUMMARY_OUT")

# Build the report; this leaves f (one row per file) and x (rules and projects) in memory
source("05b_build_storage_prototype.R")

# Each project's status and sensitivity as first suggested, as on a newly opened report
rr <- x$rules_raw
st <- rbindlist(lapply(rr$project_status, function(s)
  data.table(status = s$id, clock = s$clock, locked = list(as.character(unlist(s$locked))))))
pj <- merge(x$proj[, .(project, status, sensitive, last_change)], st, by = "status")
pj[, years := as.numeric(difftime(now, as.POSIXct(as.Date(last_change)), units = "days")) / 365.25]
pj[, limit := fifelse(sensitive, as.numeric(rr$retention$sensitive_years), as.numeric(rr$retention$nonsensitive_years))]

# Colour of every project and rule, by the same steps as the report page: until the retention
# clock has passed, locked raw data stays red and other locked data amber; sensitive green becomes amber
rule_tab <- rbindlist(lapply(c(rr$rules, list(rr$default)), function(r)
  data.table(rule_id = r$id, colour = r$colour, category = r$category, sensitive_ok = isTRUE(r$sensitive_ok))))
rule_titles <- rbindlist(lapply(c(rr$rules, list(rr$default)), function(r) data.table(rule_id = r$id, rule_title = r$title)))
by_rule <- f[, .(real = sum(size_bytes)), by = .(project, rule_id)]
by_rule <- merge(merge(by_rule, rule_tab, by = "rule_id"), pj, by = "project")
by_rule[, is_locked := mapply(function(cat, l) cat %in% l, category, locked)]
by_rule[, eff := colour]
by_rule[colour != "red" & is_locked & (clock == "none" | years < limit), eff := fifelse(category == "raw", "red", "amber")]
by_rule[eff == "green" & sensitive == TRUE & !sensitive_ok, eff := "amber"]   # unless another copy is held (sensitive_ok)
colour_sum <- function(col) by_rule[eff == col, sum(real)]

# BAM files and indexes for the age slider on the lab overview: totals by age in whole years,
# colour, sensitivity and whether a FASTQ or other copy was found (A2 and R2 are the rules for
# alignments with neither). Saved before the summary, so a summary always has this beside it.
bam <- f[grepl("\\.(bam|bai)$", rel_root, ignore.case = TRUE),
         .(project, rule_id, size_bytes, age = pmin(30L, as.integer(floor(as.numeric(difftime(now, mtime, units = "days")) / 365.25))))]
bam <- merge(bam, unique(by_rule[, .(project, rule_id, eff, sensitive)]), by = c("project", "rule_id"))
bam <- bam[, .(files = .N, bytes = sum(size_bytes)),
           by = .(age = pmax(0L, age), eff, sensitive = as.integer(sensitive), no_fastq = as.integer(rule_id %in% c("A2", "R2")))]
fwrite(bam, file.path(dirname(summary_out), "bam_age.tsv"), sep = "\t")

# Totals by file type, rule and year for the overview, using the colours worked out above.
# File types and rule names only: no file names or folder names.
eff_tab <- unique(by_rule[, .(project, rule_id, eff, rule_colour = colour)])
tr <- f[, .(files = .N, real = sum(size_bytes)), by = .(ext, year, project, rule_id)]
tr <- merge(tr, eff_tab, by = c("project", "rule_id"))
tr <- merge(tr, rule_titles, by = "rule_id")
fwrite(tr[, .(files = sum(files), real = sum(real)), by = .(ext, eff, rule_id, rule_title, rule_colour)],
       file.path(dirname(summary_out), "type_rule.tsv"), sep = "\t", quote = FALSE)
fwrite(tr[, .(files = sum(files), real = sum(real)), by = .(ext, year, eff)],
       file.path(dirname(summary_out), "type_year.tsv"), sep = "\t", quote = FALSE)

# The three accounts owning the most data, with their share of the real size, e.g.
# "alice 62%; bob 30%; carol 5%; +2 others". Shows at a glance whether a folder is shared.
own <- f[, .(real = sum(size_bytes)), by = owner][order(-real)]
own_txt <- paste(sprintf("%s %s%%", own$owner[seq_len(min(3, nrow(own)))],
                         formatC(100 * own$real[seq_len(min(3, nrow(own)))] / max(sum(own$real), 1), format = "f", digits = 0)),
                 collapse = "; ")
if (nrow(own) > 3) own_txt <- sprintf("%s; +%d other%s", own_txt, nrow(own) - 3, if (nrow(own) == 4) "" else "s")

# One row of totals. No file names or folder names: this goes on the lab page.
# SUMMARY_NAME names the row when the report folder is not the list entry (10_assess_folder.sh, 15_folder.sh)
one <- data.table(
  name = Sys.getenv("SUMMARY_NAME", basename(x$scan_root)), real = sum(f$size_bytes), alloc = sum(f$alloc_bytes),
  arch = sum(f$size_bytes[f$stubbed]), files = nrow(f), projects = nrow(x$proj),
  green = colour_sum("green"), amber = colour_sum("amber"), red = colour_sum("red"),
  owners = uniqueN(f$owner), top_owners = own_txt, last_change = format(max(f$mtime), "%Y-%m-%d"),
  rules_version = x$rules$version, built = format(now, "%Y-%m-%d %H:%M"))
fwrite(one, summary_out, sep = "\t")
