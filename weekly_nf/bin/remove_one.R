# Frozen copy for weekly_nf (from scripts/remove_v1/remove_one.R), unchanged.
# Files to remove (one scan), for the per-owner "please remove" packages: the estimator's categories and
# extra copies (this is ../estimator_v2/tape_one.R, itself a copy of cube_one.R, with the last step
# changed, marked REMOVE): every file of 10 MB or more in a removable category, or an extra copy, with
# its owner, size, space on disk, date, category, link count and how long its project folder has been idle.
# Reads the scan list only; never touches the scanned files.
#
# Usage: Rscript remove_one.R SCAN OUT.rds TARGET GROUP UNIT UNIT_ROOT TARGET_ROOT EXTRA_COPIES NOW_YYYY-MM-DD
suppressMessages(library(data.table))
a <- commandArgs(TRUE)
if (length(a) != 9) stop("Usage: Rscript remove_one.R SCAN OUT TARGET GROUP UNIT UNIT_ROOT TARGET_ROOT EXTRA_COPIES NOW")
scan <- a[1]; out <- a[2]; target <- a[3]; group <- a[4]; unit <- a[5]
unit_root <- a[6]; target_root <- a[7]; extra_file <- a[8]; now <- as.numeric(as.POSIXct(a[9]))

# Keep files of 10 MB or more; join a tab inside a file name back into the path column
# Files under 10 MB are only counted (files, bytes), into OUT.small, for the page's "not included" note
filt <- paste0("awk -F'\\t' -v OFS='\\t' -v sm=", shQuote(paste0(out, ".small")),
               " 'NR==1{w=NF; print; next} NF<w{next} $1<10000000{sn++; sb+=$1; next} NF==w{print; next} {q=$w; for(i=w+1;i<=NF;i++) q=q \" \" $i; l=\"\"; for(i=1;i<w;i++) l=l $i OFS; print l q} END{printf \"%d\\t%.0f\\n\", sn, sb > sm}'")
s <- tryCatch(fread(cmd = paste("gzip -dc", shQuote(scan), "|", filt), sep = "\t", quote = "",
                    select = c("size_bytes", "alloc_blocks", "mtime_epoch", "inode", "nlinks", "owner", "path"),   # TAPE: + alloc_blocks
                    colClasses = list(character = c("owner", "path")), integer64 = "double", showProgress = FALSE),
              error = function(e) NULL)
if (is.null(s) || !nrow(s)) { saveRDS(data.table(), out); quit(save = "no") }
s[, size_bytes := as.numeric(size_bytes)]; s[, mtime_epoch := as.numeric(mtime_epoch)]
# TAPE: on tape (migrated) = at least 64 KiB with under 10 % of its size allocated on disk, as in every scan report
s[, alloc := as.numeric(alloc_blocks) * 512][, alloc_blocks := NULL]
s[, stub := as.integer(size_bytes >= 65536 & alloc < 0.10 * size_bytes)]
s[grepl("^[0-9]+$", owner), owner := sprintf("Unknown (ID %s)", owner)]

# A hard-linked file is counted once
s <- s[is.na(inode) | !(nlinks > 1 & duplicated(inode))]

# Extra copies from step 1 (only the paths under this scan's folder)
extra <- if (file.exists(extra_file)) fread(cmd = paste("gzip -dc", shQuote(extra_file), "| awk", paste0("-v p=", shQuote(paste0(unit_root, "/"))),
                                                         "'index($0, p) == 1'"), sep = "\t", quote = "", header = FALSE,
                                            col.names = "path", colClasses = "character")$path else character()

# Paths: below the volume (for the category and origin words, as before) and below the
# person/project folder (its first folder is the project used for the idle time)
rel_vol <- substring(s$path, nchar(target_root) + 2)
rel <- if (unit == "_other") rel_vol else substring(s$path, nchar(unit_root) + 2)
lr <- tolower(rel_vol)
s[, nm := sub("[.](gz|bz2|xz|zst|ora|bgz|gzip)$", "", basename(lr))]
s[, ext := ifelse(grepl(".", nm, fixed = TRUE), sub("^.*[.]", "", nm), "")]
rx <- function(pat, x = lr) grepl(pat, x, perl = TRUE)

# Category: first match wins, from pipeline scratch down to general file types (unchanged)
cat_ <- rep(NA_character_, nrow(s)); set <- function(h, v) cat_[is.na(cat_) & h] <<- v
set(rx("(^|/)work/(stage-[0-9a-f-]+/)?[0-9a-f]{2}/[0-9a-f]{30}/"), "nextflow_work")
set(rx("/call-[^/]+/(shard-[0-9]+/)?(attempt-[0-9]+/)?inputs/"), "cromwell_inputs")
set(rx("/call-[^/]+/(shard-[0-9]+/)?(attempt-[0-9]+/)?execution/"), "cromwell_execution")
set(rx("(^|/)(\\.nextflow|\\.snakemake|__macosx|[^/]*_startmp|\\.trash-[0-9]+|blockmgr-[0-9a-f]{8}-[^/]*|spark-[0-9a-f]{8}-[^/]*)/|_stargenome/|_starpass1/") |
    rx("(^|/)(miniconda[23]?|anaconda[23]?|miniforge3?|mambaforge|micromamba|\\.conda|conda/envs|renv/library|\\.local/lib/python[^/]*|\\.cache|\\.singularity|singularity_cache|\\.apptainer)/") | s$ext %chin% c("sif", "simg"), "caches_envs")
set(rx("(^|/)(sc|spatial)_[a-z0-9_]+_cs/"), "cellranger_internal")
set(rx("(^|/)rna-?seqc[^/]*/"), "rnaseqc")
# BAMs from intermediate QC steps: read groups added (_rgadded), always an intermediate; or
# duplicate-marked (dups_marked) only when a later BAM built from it sits in the same folder (its name
# continues this one's, e.g. x.dups_marked.sorted.bam -> x.dups_marked.sorted.recal.bam). A
# duplicate-marked BAM with nothing after it is the sample's final BAM and is not counted here (fix of 30 Nov).
bam_i <- which(s$ext == "bam")
bam_t <- data.table(i = bam_i, d = dirname(lr[bam_i]), st = sub("[.]bam$", "", s$nm[bam_i]))
bam_t[, later := vapply(st, function(x) any(startsWith(st, paste0(x, ".")) | startsWith(st, paste0(x, "_"))), logical(1)), by = d]
has_later <- logical(nrow(s)); has_later[bam_t$i] <- bam_t$later
set(s$ext == "bam" & (rx("_rgadded", s$nm) | (rx("dups_marked", s$nm) & has_later)), "qc_bam_copy")
set(rx("(^|/)(tmp|temp|_tmp|\\.tmp|intermediate_bams|intermediary|intermediates?)/") & s$ext %chin% c("bam", "bai", "sam", "fastq", "fq"), "temp_alignment")
set(rx("(possorted_genome_bam|(gex|atac)_possorted_bam|possorted_bam|phased_possorted_bam|sample_alignments)\\.bam$", s$nm), "cellranger_bam")
# BAMs with a sorted, duplicate-marked or deduplicated sibling in the same folder
key <- paste(dirname(lr), s$nm); stem <- sub("[.]bam$", "", s$nm); d <- dirname(lr)
sib <- s$ext == "bam" & (paste(d, paste0(stem, ".sorted.bam")) %chin% key | paste(d, paste0(stem, ".sort.bam")) %chin% key | paste(d, paste0(stem, "_sorted.bam")) %chin% key |
  paste(d, paste0(stem, ".markdup.bam")) %chin% key | paste(d, paste0(stem, ".md.bam")) %chin% key | paste(d, paste0(stem, "_markdup.bam")) %chin% key |
  paste(d, paste0(stem, ".dedup.bam")) %chin% key | paste(d, paste0(stem, ".rmdup.bam")) %chin% key | paste(d, paste0(stem, "_dedup.bam")) %chin% key |
  (grepl("aligned[.]out[.]bam$", s$nm) & paste(d, sub("aligned[.]out[.]bam$", "aligned.sortedbycoord.out.bam", s$nm)) %chin% key))
set(sib, "bam_superseded")
set(s$ext %chin% c("bam", "cram"), "bam_plain")
set(s$ext == "bai" | s$ext == "crai", "bam_index")
set(s$ext == "sam", "sam")
set(s$ext %chin% c("mpileup", "pileup"), "pileup")
set(s$ext %chin% c("fastq", "fq") & rx("(trim|_val_[12]|_paired|_unpaired|fastp|cleaned)", s$nm), "fastq_trimmed")
set(s$ext %chin% c("fastq", "fq", "sra"), "fastq_raw")
set(s$ext %chin% c("bw", "bigwig", "wig", "bedgraph", "bdg", "bg", "tdf"), "coverage_track")
set(s$ext %chin% c("vcf", "tbi", "bcf", "gvcf", "maf"), "variants")
set(s$ext %chin% c("csv", "tsv", "txt", "tab", "gct", "bed", "json", "xml", "matrix", "log", "out", "list") & s$size_bytes > 50e6, "large_table")
set(s$ext %chin% c("fa", "fasta", "fna", "2bit", "gtf", "gff", "gff3", "fai", "dict", "amb", "ann", "bwt", "pac", "sa", "bt2", "bt2l", "ebwt", "ht2") | s$nm %chin% c("sa", "saindex", "genome"), "reference_index")
set(s$ext %chin% c("tif", "tiff", "czi", "nd2", "lif", "lsm", "oib", "oir", "ims", "vsi", "ets", "im3", "dcm", "dax", "svs", "qptiff", "scn", "ndpi", "fcs", "raw", "wiff", "mzml", "fast5", "pod5", "bcl", "cbcl"), "instrument_raw")
cat_[is.na(cat_)] <- "other"; s[, category := cat_]

# Likely origin from path words only (unchanged): public download, then human patient, human cell line, mouse
ext_pub <- rx("(^|[/_.-])(tcga|icgc|ega|egad[0-9]+|gse[0-9]+|srr[0-9]+|srp[0-9]+|prjna[0-9]+|encode|gtex|ccle|depmap|1000g|1kg|gnomad|public[_ -]?data(sets)?|geo|cbioportal)([/_.-]|$)")
mouse <- rx("(mm9|mm10|mm39|grcm3[89]|mouse|murine|mus_?musculus|ensmusg)")
human <- rx("(hg19|hg38|grch3[78]|b37|hs37d5|human|homo_?sapiens|ensg[0-9])")
cell <- rx("(cell_?lines?|mcf-?7|k562|molm-?13|mv4-?11|hela|hek-?293|thp-?1|oci-?aml|jurkat|u937|hl-?60|kasumi|nalm|a549|hct116|lncap|sk-?br|t47d|mda-?mb|ovcar|kuramochi|crispr|shrna|organoid_line)")
pat <- rx("(patient|(^|[/_-])pt[_-]?[0-9]|clinical|trial|biopsy|tumou?r|germline|familial|cohort|kconfab|ffpe|pbmc|bone_?marrow|diagnos|relapse|remission|wgs|exome|wes[/_.-]|ctdna|cfdna|liquid_biopsy|bm_?[0-9])")
s[, origin := fifelse(ext_pub, "public_download", fifelse(mouse & !human, "mouse", fifelse(cell, "human_cell_line", fifelse(pat, "likely_patient", fifelse(human, "human_unlabelled", "unknown")))))]

# Age bands by modification time
s[, age := (now - mtime_epoch) / 86400 / 365.25]
s[, ab := as.integer(cut(age, c(-Inf, 1, 2, 3, 4, 5, 7, 10, Inf), right = FALSE))]
# Idle: years since anything of 10 MB or more changed in the same project folder (the first folder
# below the person/project folder; for loose files, the first folder below the volume)
s[, top := sub("/.*$", "", rel)]
s[, idle := (now - max(mtime_epoch)) / 86400 / 365.25, by = top]
s[, ib := as.integer(cut(idle, c(-Inf, 1, 2, 3, 4, 5, Inf), right = FALSE))]
# Copies: an extra copy anywhere on the cluster (same name and size, 1 GB or more; step 1)
s[, dup := as.integer(path %chin% extra)]

# REMOVE: the removable files - extra copies (1 GB+, any kind) and the pipeline, temporary and cache
# categories - one row each, with what the packages show. The idle years of the file's project folder
# (top folder under the scanned unit) mark pipeline folders that may still be in use.
removable <- c("nextflow_work", "cromwell_inputs", "cromwell_execution", "caches_envs", "sam",
               "temp_alignment", "qc_bam_copy", "cellranger_internal")
r <- s[dup == 1 | category %chin% removable,
       .(owner, path, size_bytes, alloc, stub, mtime_epoch, nlinks, category, dup, idle)]
r[, `:=`(target = target, group = group, unit = unit)]
saveRDS(r, out)
