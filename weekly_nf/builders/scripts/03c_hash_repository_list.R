# Frozen copy for weekly_nf (from scripts/03c_hash_repository_list.R); run from this folder, so it uses the pipeline's classifier and rules.
# Make a shareable copy of the repository FASTQ list (03a): one hashed key per file,
# with no file names or paths. Pages built from it match files exactly as the readable
# list does. Hashes of predictable names can sometimes be reversed by guessing, so this
# reduces the risk of sharing the list rather than removing it.
#
# Usage (from the scripts folder):
#   Rscript 03c_hash_repository_list.R INPUT.tsv.gz OUTPUT.tsv.gz
# Needs the R packages data.table and digest.

source("cleanup_classifier.R")

# Arguments; fail fast on anything missing
args <- commandArgs(trailingOnly = TRUE)
if (length(args) != 2) stop("Usage: Rscript 03c_hash_repository_list.R INPUT.tsv.gz OUTPUT.tsv.gz")
if (!file.exists(args[1])) stop("repository list not found: ", args[1])

# Read only the name and size columns of the readable list
repo <- fread(cmd = paste("gzip -dc", shQuote(args[1])), sep = "\t", quote = "",
              select = c("name", "size_bytes"), integer64 = "double")

# Keep one sorted key per distinct name and size, so the original order isn't preserved
keys <- setnames(data.table(sort(unique(repo_key(repo$name, repo$size_bytes)))), "key")
fwrite(keys, args[2], sep = "\t", compress = "gzip")
cat(sprintf("Wrote %s: %s keys from %s files\n", args[2], format(nrow(keys), big.mark = ","), format(nrow(repo), big.mark = ",")))
