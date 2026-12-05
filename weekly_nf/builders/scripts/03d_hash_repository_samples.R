# Frozen copy for weekly_nf (from scripts/03d_hash_repository_samples.R); run from this folder, so it uses the pipeline's classifier and rules.
# Make the repository sample list used to tie BAMs and trimmed FASTQ to raw data: one row per
# sample, with its name replaced by a one-way key. No file or folder names are in the output.
#
# Usage (from the scripts folder):
#   Rscript 03d_hash_repository_samples.R ../data/repository/repo_fastqs_<date>.tsv.gz
# Result: repo_samples_hashed_<date>.tsv.gz beside it; columns key, dirs (folders holding the
# sample), bytes (raw FASTQ bytes in total), newest (newest file date, epoch seconds).

suppressMessages(library(data.table))
source("cleanup_classifier.R")

# Fail fast on missing input
args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 1 || !file.exists(args[1])) stop("give an existing repo_fastqs_<date>.tsv.gz")
out <- file.path(dirname(args[1]), sub("^repo_fastqs_", "repo_samples_hashed_", basename(args[1])))
rules <- load_rules("../rules/cleanup_rules.yaml")

# Raw FASTQ only, one row per sample
r <- fread(cmd = paste("gzip -dc", shQuote(args[1])), sep = "\t", quote = "", integer64 = "double",
           select = c("name", "size_bytes", "mtime_epoch", "path"))
r <- r[!grepl(rules$patterns$trimmed_fastq, name, ignore.case = TRUE, perl = TRUE)]
r[, `:=`(sample = sample_from_fastq(name), folder = dirname(path))]
s <- r[, .(dirs = uniqueN(folder), bytes = sum(size_bytes), newest = max(mtime_epoch)), by = sample]

# Replace names with keys and write
s[, key := sample_key(sample)]
fwrite(s[, .(key, dirs, bytes, newest)], out, sep = "\t")
cat(sprintf("Wrote %s: %s samples from %s files\n", out, format(nrow(s), big.mark = ","), format(nrow(r), big.mark = ",")))
