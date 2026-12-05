# Frozen copy for weekly_nf (from scripts/owner_pages_v2/tabs_lib.R); added for weekly_nf (5 Dec 2026):
# read_scan_chunked(), for very large splits and for one tab of a page built as its own task.
# Single-pass versions of the frozen 0.7.0 page builders (reports/<RUN>/_build/scripts), for
# build_tabs.R. The frozen files are sourced and used unchanged; the code below is their own,
# taken apart so that one R run can build every tab of a person:
#   read_scan()       = the reading part of load_classified() (storage_data.R)
#   classify_scope()  = the rest of load_classified(), on lines already read
#   page_data()       = the body of 05_build_storage_report.R, as a function
#   write_summary()   = the body of 08b_build_person.R, as a function
# Any change to the rules or pages belongs in the frozen builders, then here.
# Run from the frozen scripts folder (it reads ../rules/cleanup_rules.yaml).
# Metadata only: reads scan files, never the scanned data.

# The frozen function library: classifier, effective colours, page parts, embedding
source("storage_data.R")

# Read one scan file, as load_classified() does: sizes as plain numbers, tabs in names joined
# back into the path, stray bytes shown as <xx>, hard links counted once (over the whole file).
read_scan <- function(scan) {
  if (!file.exists(scan)) stop("scan file not found: ", scan)
  con <- gzfile(scan); header <- strsplit(readLines(con, n = 1), "\t", fixed = TRUE)[[1]]; close(con)
  join <- paste0("awk -F'\\t' -v OFS='\\t' 'NR==1{w=NF; print; next} NF==w{print; next} ",
                 "NF>w{p=$w; for(i=w+1;i<=NF;i++) p=p \" \" $i; print_line=\"\"; for(i=1;i<w;i++) print_line=print_line $i OFS; print print_line p; next} ",
                 "{bad++} END{if(bad>0) printf \"%d scan lines left out\\n\", bad > \"/dev/stderr\"}'")
  s <- fread(cmd = paste("gzip -dc", shQuote(scan), "|", join), sep = "\t", quote = "",
             colClasses = list(character = intersect(c("path", "owner"), header), numeric = intersect(c("size_bytes", "alloc_blocks"), header)), integer64 = "double")
  bad <- !validUTF8(s$path)
  if (any(bad)) s[bad, path := iconv(path, "UTF-8", "UTF-8", sub = "byte")]
  if ("inode" %in% names(s)) s <- s[is.na(inode) | !(nlinks > 1 & duplicated(inode))]
  s
}

# The repository lists (03a/03c and 03d), read once for all tabs, as load_classified() does
read_repo <- function(repo_file) {
  repo <- if (nzchar(repo_file)) {
    if (!file.exists(repo_file)) stop("repository list not found: ", repo_file)
    rp <- fread(cmd = paste("gzip -dc", shQuote(repo_file)), sep = "\t", quote = "", integer64 = "double")
    if ("key" %in% names(rp)) rp[, .(key = as.character(key))] else rp[, .(name, size_bytes)]
  } else NULL
  repo_samples <- NULL
  if (nzchar(repo_file)) {
    sf <- file.path(dirname(repo_file), sub("^repo_fastqs(_hashed)?_", "repo_samples_hashed_", basename(repo_file)))
    if (file.exists(sf)) repo_samples <- fread(cmd = paste("gzip -dc", shQuote(sf)), sep = "\t", integer64 = "double",
                                               colClasses = list(character = "key"))
  }
  list(repo = repo, repo_samples = repo_samples)
}

# For very large splits only (build_tabs.R decides): combine files under `mb` MB into one row per
# folder, file type, owner, year last changed and archived status. A row keeps the files' summed
# real and on-disk size, their newest date and how many they are (n_files), so totals, file counts,
# years and archived sizes stay exact; the colours of these small files become approximate, as the
# rules then see one row per folder and type. Small files the rules look for by name stay on their
# own: RNA-SeQC summaries, STAR indexes, run records (rec_rx in cleanup_classifier.R), Cell Ranger
# matrices and BAMs, FASTQ and SRA files, MISO summaries, and names that look sensitive.
# Returns the lines in scan form, plus stubbed and n_files (1 for a file on its own).
lump_small <- function(s, rules, rules_raw, mb = 1) {
  # Each file's archived status, as classify_scope() decides it, before sizes are summed
  s[, stubbed := size_bytes >= 64 * 1024 & alloc_blocks * 512 < 0.10 * size_bytes]
  small <- which(s$size_bytes < mb * 1024^2)
  path <- s$path[small]
  name <- basename(path)

  # Small files the rules need by name stay on their own (patterns from cleanup_classifier.R and the rules)
  rec_rx <- "(^|/)(_cmdline|_invocation|_mrosource|_versions|nextflow\\.config|\\.nextflow\\.log[^/]*|multiqc_report\\.html)$|(^|/)(pipeline_info|\\.nextflow)/|\\.[oe][0-9]{5,}$|(^|/)slurm-[0-9]+\\.out$"
  cr_name_rx <- "^(?:(?:sample_)?filtered_(?:feature|gene|peak)_bc_matri[^/]*|sample_(?:filtered_)?feature_bc_matrix[^/]*|(?:sample_)?molecule_info\\.h5)$"
  keep <- tolower(name) %chin% c("metrics.tsv", "report.html", "countmetrics.html") | name == "SAindex" |
    grepl(rec_rx, path, perl = TRUE) | grepl(cr_name_rx, name, perl = TRUE) |
    grepl(rules$patterns$cellranger_bam, path, ignore.case = TRUE, perl = TRUE) |
    grepl("\\.(f(ast)?q|sra)(\\.(gz|bz2|xz|zst|ora))?$", name, ignore.case = TRUE, perl = TRUE) |
    grepl("\\.miso_summary(\\.gz)?$", name, ignore.case = TRUE) |
    grepl(rules_raw$sensitivity$suspect_regex, name, ignore.case = TRUE, perl = TRUE)
  lump <- small[!keep]
  rm(path, keep)
  if (!length(lump)) { s[, n_files := 1L]; return(s) }

  # The rest: file type as the pages work it out (last extension, keeping a compression suffix),
  # and the year as the pages show it
  L <- s[lump, .(size_bytes, alloc_blocks, mtime_epoch, owner, stubbed, dir = dirname(path))]
  nm <- name[match(lump, small)]
  rm(name)
  has_ext <- grepl("\\.[A-Za-z0-9]{1,10}(\\.(gz|bz2|xz|zst))?$", nm, perl = TRUE)
  L[, ext := ""]
  L[has_ext, ext := tolower(sub("^.*?((\\.[A-Za-z0-9]{1,10})(\\.(gz|bz2|xz|zst))?)$", "\\1", nm[has_ext], perl = TRUE))]
  rm(nm, has_ext)
  L[, year := as.integer(format(as.POSIXct(mtime_epoch, origin = "1970-01-01"), "%Y"))]

  # One row per folder, type, owner, year and archived status, named after what it holds
  G <- L[, .(size_bytes = sum(size_bytes), alloc_blocks = sum(alloc_blocks), mtime_epoch = max(mtime_epoch),
             n_files = .N), by = .(dir, ext, owner, year, stubbed)]
  rm(L)
  G[, path := sprintf("%s/[%s files under %s MB]%s", dir, format(n_files, big.mark = ",", trim = TRUE), mb, ext)]
  # Combined rows are not hard links of anything: each gets its own (negative) inode
  G[, `:=`(inode = -seq_len(.N), nlinks = 1L)]
  cat(sprintf("%s small files (under %s MB) combined into %s rows; %s lines in all now\n",
              format(length(lump), big.mark = ","), mb, format(nrow(G), big.mark = ","),
              format(nrow(s) - length(lump) + nrow(G), big.mark = ",")))

  # The files on their own, then the combined rows, in the scan's columns
  s[, n_files := 1L]
  cols <- names(s)
  out <- rbind(s[-lump], G[, ..cols])
  out
}

# Very large splits, and one tab of a page built on its own (weekly_nf, 5 Dec 2026): the scan is read
# a piece at a time (chunk_lines lines), keeping only lines under `root` ("" or "/" = all), and with
# lump = TRUE each piece's small files are combined (lump_small) before the next is read, so memory
# holds one raw piece plus what is left of the others, not the whole split (bioinf's 83 M lines in run
# 261129). Combined rows of the same folder, type, owner, year and archived status from different pieces
# are then merged, so the result is the same rows as lump_small on the whole scan. Lines are joined and
# bytes fixed as read_scan() does; hard links count once: a line with more than one link is left out
# when an earlier line with more than one link had the same inode (read_scan compares against every
# earlier line, which only differs for inode numbers shared across volumes).
read_scan_chunked <- function(scan, root = "", chunk_lines = 5e6, lump = FALSE, rules = NULL, rules_raw = NULL, mb = 1) {
  if (!file.exists(scan)) stop("scan file not found: ", scan)
  con <- gzfile(scan); header <- strsplit(readLines(con, n = 1), "\t", fixed = TRUE)[[1]]; close(con)
  root <- sub("/+$", "", root)
  # Decompress once into pieces of chunk_lines lines, each with the header, on local disk: lines whose
  # name held a tab joined back (as read_scan), lines outside root left out
  tmp <- tempfile("scan_pieces_"); dir.create(tmp); on.exit(unlink(tmp, recursive = TRUE), add = TRUE)
  split <- paste0("LC_ALL=C awk -F'\\t' -v OFS='\\t' -v root=", shQuote(root), " -v n=", format(chunk_lines, scientific = FALSE),
                  " -v d=", shQuote(tmp), " '",
                  "NR==1{w=NF; hdr=$0; next} ",
                  "NF<w{bad++; next} ",
                  "NF>w{p=$w; for(i=w+1;i<=NF;i++) p=p \" \" $i; l=\"\"; for(i=1;i<w;i++) l=l $i OFS; $0=l p} ",
                  "root!=\"\" && index($w, root \"/\")!=1 {next} ",
                  "k%n==0{if(f) close(f); f=sprintf(\"%s/p%06d.tsv\", d, k/n); print hdr > f} ",
                  "{print > f; k++} ",
                  "END{if(bad>0) printf \"%d scan lines left out\\n\", bad > \"/dev/stderr\"}'")
  if (system(paste("gzip -dc", shQuote(scan), "|", split)) != 0) stop("could not read ", scan)
  pieces <- sort(list.files(tmp, pattern = "^p[0-9]+[.]tsv$", full.names = TRUE))
  if (!length(pieces)) stop("no scanned file is under ", if (nzchar(root)) root else "/")
  seen <- numeric(0)
  out <- vector("list", length(pieces))
  for (i in seq_along(pieces)) {
    s <- fread(pieces[i], sep = "\t", quote = "",
               colClasses = list(character = intersect(c("path", "owner"), header), numeric = intersect(c("size_bytes", "alloc_blocks"), header)), integer64 = "double")
    unlink(pieces[i])
    bad <- !validUTF8(s$path)
    if (any(bad)) s[bad, path := iconv(path, "UTF-8", "UTF-8", sub = "byte")]
    if ("inode" %in% names(s)) {
      multi <- !is.na(s$inode) & s$nlinks > 1
      drop <- multi & (duplicated(s$inode) | s$inode %in% seen)
      seen <- c(seen, unique(s$inode[multi & !drop]))
      s <- s[!drop]
    }
    out[[i]] <- if (lump) lump_small(s, rules, rules_raw, mb) else s
    rm(s); invisible(gc())
  }
  s <- rbindlist(out, use.names = TRUE, fill = TRUE); rm(out)
  if (!lump) return(s)

  # Combined rows of the same folder, type, owner, year and archived status from different pieces: one
  # row, named and numbered as lump_small names them
  cmb <- which(s$inode < 0)
  if (length(cmb)) {
    G <- s[cmb, .(size_bytes, alloc_blocks, mtime_epoch, owner, stubbed, n_files, dir = dirname(path),
                  ext = sub("^.*MB\\]", "", basename(path)),
                  year = as.integer(format(as.POSIXct(mtime_epoch, origin = "1970-01-01"), "%Y")))]
    G <- G[, .(size_bytes = sum(size_bytes), alloc_blocks = sum(alloc_blocks), mtime_epoch = max(mtime_epoch),
               n_files = sum(n_files)), by = .(dir, ext, owner, year, stubbed)]
    G[, path := sprintf("%s/[%s files under %s MB]%s", dir, format(n_files, big.mark = ",", trim = TRUE), mb, ext)]
    G[, `:=`(inode = -seq_len(.N), nlinks = 1L)]
    cols <- names(s)
    s <- rbind(s[-cmb], G[, ..cols])
    cat(sprintf("%d pieces: %s combined rows after merging, %s lines in all\n", length(pieces),
                format(nrow(G), big.mark = ","), format(nrow(s), big.mark = ",")))
  }
  s
}

# Classify the files under scan_root, exactly as load_classified() does after reading.
# Each tab is classified on its own files only: copies are looked for within the tab, so the
# Total (which also finds copies across volumes) can't be reused for the volume tabs.
classify_scope <- function(s, scan_root, project_level, rp, rules, rules_raw,
                           register_file = "../rules/project_register.tsv", now = Sys.time()) {
  scan_root <- sub("/+$", "", scan_root)
  # Only files under scan_root are used, the rest are counted
  inside <- startsWith(s$path, paste0(scan_root, "/"))
  n_outside <- sum(!inside)
  # The Total holds every line: use the lines already read rather than a second copy of them
  if (n_outside > 0) s <- s[inside]
  if (!nrow(s)) stop("no scanned file is under ", scan_root)

  # Project = the first project_level folders below scan_root (as in load_classified)
  rel_root <- substring(s$path, nchar(scan_root) + 2)
  project <- sub(sprintf("^([^/]+(?:/[^/]+){0,%d}).*$", project_level - 1), "\\1",
                 dirname(rel_root), perl = TRUE)
  f <- data.table(project = ifelse(project == ".", "(top level)", project),
                  rel = ifelse(project == ".", rel_root, substring(rel_root, nchar(project) + 2)),
                  rel_root = rel_root,
                  size_bytes = s$size_bytes, alloc_bytes = s$alloc_blocks * 512,
                  mtime = as.POSIXct(s$mtime_epoch, origin = "1970-01-01"),
                  inode = if ("inode" %in% names(s)) s$inode else seq_len(nrow(s)),
                  owner = if ("owner" %in% names(s)) s$owner else NA_character_,
                  # Files per row: 1, or the number of small files in a combined row (lump_small)
                  n = if ("n_files" %in% names(s)) s$n_files else 1L)
  # Archived (stubbed) files: >= 64 KiB with < 10 % allocated. A combined row was already
  # decided file by file (lump_small), since its sums could look archived when no file is.
  if ("stubbed" %in% names(s)) f[, stubbed := s$stubbed] else
    f[, stubbed := size_bytes >= 64 * 1024 & alloc_bytes < 0.10 * size_bytes]
  rm(s, rel_root, project)
  f[is.na(owner) | owner == "", owner := "(not recorded)"]
  f[grepl("^[0-9]+$", owner), owner := sprintf("Unknown (ID %s)", owner)]
  # A modification date after the scan is impossible (a wrong clock or a damaged timestamp; seen up to
  # the year 2101). Such a file takes the newest real date in its folder, else in its project, else
  # the build time, so it can't make a project look recently changed. The count is reported.
  fut <- which(f$mtime > now)
  if (length(fut)) {
    fdir <- dirname(f$rel_root); need <- unique(fdir[fut])
    sel <- which(fdir %chin% need & f$mtime <= now)
    by_dir <- data.table(d = fdir[sel], t = as.numeric(f$mtime[sel]))[, .(t = max(t)), by = d]
    by_proj <- f[mtime <= now & project %chin% unique(f$project[fut]), .(t = max(as.numeric(mtime))), by = project]
    v <- by_dir$t[match(fdir[fut], by_dir$d)]
    miss <- is.na(v); v[miss] <- by_proj$t[match(f$project[fut][miss], by_proj$project)]
    v[is.na(v)] <- as.numeric(now)
    f[fut, mtime := as.POSIXct(v, origin = "1970-01-01")]
    message(sprintf("%d file(s) dated after the scan took the newest real date of their folder or project", length(fut)))
    rm(fdir, need, sel, by_dir, by_proj, v, miss)
  }
  rm(fut)

  # Classify every file, then attach each rule's category
  cl <- classify_files(f[, .(project, rel, size_bytes, mtime, inode)], rules, repo = rp$repo, now = now, repo_samples = rp$repo_samples)
  cat_of <- c(setNames(vapply(rules$rules, `[[`, "", "category"), vapply(rules$rules, `[[`, "", "id")),
              setNames(rules$default$category, rules$default$id))
  f[, `:=`(rule_id = cl$rule_id, category = cat_of[cl$rule_id], file_class = cl$file_class,
           origin = cl$origin, lineage = cl$lineage, folder_idle_years = cl$folder_idle_years,
           repro_tier = cl$repro_tier, process_record = cl$process_record, rule_before_gate = cl$rule_before_gate)]
  rm(cl)

  # Per project: size, and when it last changed (scratch and software files ignored for the date)
  proj <- f[, .(files = sum(n), real = sum(size_bytes),
                last_change = { x <- mtime[!category %in% c("scratch", "software")]
                                if (length(x)) max(x) else max(mtime) }), by = project]

  # Suggested sensitivity: the register, else the suspect paths, else not sensitive
  reg <- if (file.exists(register_file)) fread(register_file, sep = "\t") else
    data.table(project = character(), sensitivity = character())
  for (col in c("required_record", "legal_hold")) if (!col %in% names(reg)) reg[, (col) := NA_character_]
  sus_rx <- rules_raw$sensitivity$suspect_regex
  hits <- f[grepl(sus_rx, rel, ignore.case = TRUE, perl = TRUE) & !not_data_evidence(rel, rules),
            .(hit = regmatches(rel[1], regexpr(sus_rx, rel[1], ignore.case = TRUE, perl = TRUE)), n_hit = sum(n)),
            by = project]
  proj <- merge(proj, hits, by = "project", all.x = TRUE)
  proj <- merge(proj, reg[, .(project, sensitivity, required_record, legal_hold)], by = "project", all.x = TRUE)
  proj[, `:=`(
    sensitive = fifelse(!is.na(sensitivity), grepl("patient|clinical|controlled", sensitivity), !is.na(hit)),
    sensitive_why = fifelse(!is.na(sensitivity), paste0("register: ", sensitivity),
                            fifelse(!is.na(hit), sprintf("%s path(s) match '%s'", n_hit, hit),
                                    "nothing suspicious in the paths")))]

  # Suggested status and data category, as in load_classified()
  age_months <- as.numeric(difftime(now, proj$last_change, units = "days")) / 30.44
  proj[, status := fifelse(age_months <= rules$thresholds$active_months, "active", "inactive_unpublished")]
  is_pub <- proj$status == "inactive_published"
  level <- function(w) grepl(w, ifelse(is.na(proj$sensitivity), "", proj$sensitivity))
  proj[, `:=`(policy_known = !is.na(sensitivity),
    required_record = required_record %chin% "yes",
    data_category = fifelse(legal_hold %chin% "yes", "legal_hold",
      fifelse(level("diagnostic|clinical"), "diagnostic",
      fifelse(level("permanent"), "permanent_genetic",
      fifelse(level("trial"), "clinical_trial",
      fifelse(level("minors"), "minors",
      fifelse(level("patient|controlled"), fifelse(is_pub, "patient_published", "patient_unpublished"),
      fifelse(is.na(sensitivity) & sensitive, "suspected_patient",
              fifelse(is_pub, "ordinary_published", "ordinary_unpublished")))))))))]
  setorder(proj, -real)
  list(f = f, proj = proj, n_outside = n_outside, rules = rules, rules_raw = rules_raw,
       scan_root = scan_root)
}

# The page data, exactly as 05_build_storage_report.R builds it (the overview and the cart
# get the same data; only the template, the file list and prepare_page_data differ).
# Adds ext, year and the page indexes to x$f by reference; 08b's summary needs ext and year.
# Returns the data, the file list to write beside the cart, and the numbers for the log.
page_data <- function(x, project_level, scan_name, repo_file, register_file, now) {
  f <- x$f; proj <- x$proj
  f[, `:=`(p = match(project, proj$project) - 1L, r = rule_index(x, rule_id))]

  # File owners, largest first. With only one owner the page shows no person section.
  owner_names <- f[, .(real = sum(size_bytes)), by = owner][order(-real), owner]
  has_owners <- length(owner_names) > 1
  f[, o := match(owner, owner_names) - 1L]

  # Folder tree: every folder that holds files, plus all its ancestors
  f[, dir := fifelse(dirname(rel_root) == ".", "", dirname(rel_root))]
  dirs_with_files <- unique(f$dir)
  anc <- unique(unlist(lapply(strsplit(dirs_with_files[dirs_with_files != ""], "/", fixed = TRUE), function(p)
    Reduce(function(a, b) paste(a, b, sep = "/"), p, accumulate = TRUE))))
  dirs <- data.table(path = c("", sort(anc)))
  dirs[, `:=`(i = .I - 1L, name = fifelse(path == "", basename(x$scan_root), basename(path)),
              parent_path = fifelse(grepl("/", path), dirname(path), fifelse(path == "", NA_character_, "")))]
  dirs[, depth := fifelse(path == "", 0L, lengths(regmatches(path, gregexpr("/", path, fixed = TRUE))) + 1L)]

  # Cap the tree at DIR_MAX folders (largest first, plus projects and their parents)
  dir_max <- as.numeric(Sys.getenv("DIR_MAX", "20000"))
  n_dirs_all <- nrow(dirs)
  dirs[, below := 0]
  own <- f[, .(real = sum(size_bytes)), by = dir]
  dirs[own, below := i.real, on = .(path = dir)]
  for (lv in rev(seq_len(max(dirs$depth)))) {
    up <- dirs[depth == lv, .(add = sum(below)), by = parent_path]
    dirs[up, below := below + i.add, on = .(path = parent_path)]
  }
  keep <- if (n_dirs_all <= dir_max) rep(TRUE, n_dirs_all) else
    seq_len(n_dirs_all) %in% head(order(-dirs$below), dir_max) | dirs$path %chin% c("", x$proj$project)
  par_row <- match(dirs$parent_path, dirs$path)
  for (lv in rev(seq_len(max(dirs$depth)))) {
    kids <- which(dirs$depth == lv & keep)
    keep[par_row[kids]] <- TRUE
  }
  shown <- seq_len(n_dirs_all)
  for (lv in seq_len(max(dirs$depth))) {
    dr <- which(dirs$depth == lv & !keep)
    shown[dr] <- shown[par_row[dr]]
  }
  # Files: their shown folder, and their name relative to it
  f[, row := match(dir, dirs$path)]
  f[, srow := shown[row]]
  f[, fname := fifelse(srow == row, basename(rel_root),
                       substring(rel_root, fifelse(dirs$path[srow] == "", 1L, nchar(dirs$path[srow]) + 2L)))]
  f[, shown_dir := dirs$path[srow]]
  f[, c("row", "srow") := NULL]
  dirs <- dirs[keep]
  dirs[, i := .I - 1L]
  dirs[, parent := match(parent_path, path) - 1L]
  dirs[is.na(parent), parent := -1L]
  f[, d := match(shown_dir, dirs$path) - 1L]

  # The project each folder belongs to; folders above project level belong to none (-1)
  dir_proj <- sub(sprintf("^([^/]+(?:/[^/]+){0,%d}).*$", project_level - 1), "\\1", dirs$path, perl = TRUE)
  dir_proj[dirs$path == ""] <- "(top level)"
  dirs[, p := match(dir_proj, proj$project) - 1L]
  dirs[is.na(p), p := -1L]

  # The three largest files directly in each folder
  dtop <- f[order(-size_bytes), .(names = list(head(fname, 3)), sizes = list(head(size_bytes, 3))), by = d]
  dirs[, `:=`(top_names = list(character()), top_sizes = list(numeric()))]
  dirs[dtop$d + 1L, `:=`(top_names = dtop$names, top_sizes = dtop$sizes)]

  # Files directly in each folder, split by project, rule and owner
  cells <- f[, .(files = sum(n), real = sum(size_bytes), alloc = sum(alloc_bytes),
                 arch = sum(size_bytes[stubbed]),
                 mday = as.integer(as.numeric(max(mtime)) %/% 86400)), by = .(d, p, r, o)]

  # File types: last extension, keeping a compression suffix
  nm <- basename(f$rel_root)
  has_ext <- grepl("\\.[A-Za-z0-9]{1,10}(\\.(gz|bz2|xz|zst))?$", nm, perl = TRUE)
  f[, ext := "(no extension)"]
  f[has_ext, ext := tolower(sub("^.*?((\\.[A-Za-z0-9]{1,10})(\\.(gz|bz2|xz|zst))?)$", "\\1", nm[has_ext], perl = TRUE))]
  rm(nm, has_ext)
  ext_names <- f[, .(real = sum(size_bytes)), by = ext][order(-real), ext]
  types <- f[, .(files = sum(n), real = sum(size_bytes)), by = .(e = match(ext, ext_names) - 1L, p, r, o)]

  # Real size per year last changed
  f[, year := as.integer(format(mtime, "%Y"))]
  years <- f[, .(files = sum(n), real = sum(size_bytes), arch = sum(size_bytes[stubbed])), by = .(year, p, r, o)]

  # The 100 largest files
  top_i <- head(order(-f$size_bytes), 100)
  top <- f[top_i, .(path = rel_root, p, r, size = size_bytes, stubbed, date = format(mtime, "%Y-%m-%d"), o)]
  top[, k := top_i - 1L]

  # Every file, for the cart (left out above FILE_LIST_MAX files)
  file_max <- as.numeric(Sys.getenv("FILE_LIST_MAX", "250000"))
  # Above FILE_LIST_MAX rows the page carries the FILE_LIST_MAX largest (kept in scan order), so the
  # cart, right-click, + and the largest-files table work for them; the smaller files are only in the
  # full list beside the page, and the page says so (meta: files_partial, files_listed, files_min_size)
  keep <- if (nrow(f) <= file_max) seq_len(nrow(f)) else sort(head(order(-f$size_bytes), file_max))
  fl <- f[keep]
  files <- if (length(keep))
    list(d = I(fl$d), name = I(fl$fname), size = I(fl$size_bytes), p = I(fl$p),
         r = I(fl$r), arch = I(as.integer(fl$stubbed)), e = I(match(fl$ext, ext_names) - 1L),
         o = if (has_owners) I(fl$o)) else list()
  # The largest files point at their place in that list
  top[, k := match(top_i, keep) - 1L]
  # Files the list covers (a row can stand for several small files in the low-memory builders)
  n_listed <- if ("n" %in% names(fl)) sum(fl$n) else nrow(fl)

  # The full file list for beside the cart: path, size, last change, owner, project, rule, colour
  rule_ids <- c(vapply(x$rules$rules, `[[`, "", "id"), x$rules$default$id)
  rule_cols <- c(vapply(x$rules$rules, `[[`, "", "colour"), x$rules$default$colour)
  file_list <- function() f[order(-size_bytes), .(path = file.path(x$scan_root, rel_root), size_bytes, modified = format(mtime, "%Y-%m-%d"),
                                                 owner, project, rule = rule_ids[r + 1L], rule_colour = rule_cols[r + 1L], archived = as.integer(stubbed))]

  # Everything the page needs (meta$file_list is set per page)
  data <- c(list(meta = list(
    scans = I(scan_name), scan_root = x$scan_root, n_outside = x$n_outside,
    repo_file = if (nzchar(repo_file)) basename(repo_file) else "",
    register = if (file.exists(register_file)) basename(register_file) else "",
    rules_version = x$rules$version, built = format(now, "%Y-%m-%d %H:%M"),
    active_months = x$rules$thresholds$active_months, n_files = sum(f$n),
    project_level = project_level, has_files = length(files) > 0,
    files_partial = length(keep) < nrow(f), files_listed = n_listed, files_listed_real = sum(fl$size_bytes),
    files_all_real = sum(f$size_bytes), files_min_size = if (length(keep)) min(fl$size_bytes) else 0,
    n_dirs_all = n_dirs_all, n_dirs_shown = nrow(dirs), file_list = "")),
    page_common(x),
    list(dirs = list(name = I(dirs$name), parent = I(dirs$parent), p = I(dirs$p),   # I(): stays a list with one folder
                     top_names = dirs$top_names, top_sizes = dirs$top_sizes),
         files = files,
         owners = if (has_owners) I(owner_names) else I(character()),
         cells = unname(as.matrix(cells[, .(d, p, r, files, real, alloc, arch, mday, o)])),
         ext_names = I(ext_names),
         types = unname(as.matrix(types[, .(e, p, r, files, real, o)])),
         years = unname(as.matrix(years[, .(year, p, r, files, real, arch, o)])),
         top = list(path = I(top$path), p = I(top$p), r = I(top$r), size = I(top$size),
                    stubbed = I(top$stubbed), date = I(top$date), k = I(top$k), o = I(top$o))))
  list(data = data, file_list = file_list, n_files = sum(f$n), n_dirs = nrow(dirs), n_dirs_all = n_dirs_all,
       file_max = file_max)
}

# The overview's changes to the data, from 05b_build_storage_prototype.R
prepare_overview <- function(data) {
  data$categories <- lapply(data$categories, function(x) x[c("id", "label")])
  data$statuses <- lapply(data$statuses, function(x) x[setdiff(names(x), "description")])
  data
}

# One person's totals for the lab pages, exactly as 08b_build_person.R writes them:
# summary.tsv, and beside it bam_age.tsv, type_rule.tsv and type_year.tsv. Needs x$f after page_data().
write_summary <- function(x, summary_out, summary_name, now) {
  f <- x$f
  rr <- x$rules_raw
  st <- rbindlist(lapply(rr$project_status, function(s)
    data.table(status = s$id, clock = s$clock, locked = list(as.character(unlist(s$locked))))))
  pj <- merge(x$proj[, .(project, status, sensitive, last_change)], st, by = "status")
  pj[, years := as.numeric(difftime(now, as.POSIXct(as.Date(last_change)), units = "days")) / 365.25]
  pj[, limit := fifelse(sensitive, as.numeric(rr$retention$sensitive_years), as.numeric(rr$retention$nonsensitive_years))]

  # Colour of every project and rule, as on a newly opened page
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

  # BAM files and indexes by age, colour, sensitivity and whether a FASTQ was found
  bam <- f[grepl("\\.(bam|bai)$", rel_root, ignore.case = TRUE),
           .(project, rule_id, size_bytes, n, age = pmin(30L, as.integer(floor(as.numeric(difftime(now, mtime, units = "days")) / 365.25))))]
  bam <- merge(bam, unique(by_rule[, .(project, rule_id, eff, sensitive)]), by = c("project", "rule_id"))
  bam <- bam[, .(files = sum(n), bytes = sum(size_bytes)),
             by = .(age = pmax(0L, age), eff, sensitive = as.integer(sensitive), no_fastq = as.integer(rule_id %in% c("A2", "R2")))]
  fwrite(bam, file.path(dirname(summary_out), "bam_age.tsv"), sep = "\t")

  # Totals by file type, rule and year (no file or folder names)
  eff_tab <- unique(by_rule[, .(project, rule_id, eff, rule_colour = colour)])
  tr <- f[, .(files = sum(n), real = sum(size_bytes)), by = .(ext, year, project, rule_id)]
  tr <- merge(tr, eff_tab, by = c("project", "rule_id"))
  tr <- merge(tr, rule_titles, by = "rule_id")
  fwrite(tr[, .(files = sum(files), real = sum(real)), by = .(ext, eff, rule_id, rule_title, rule_colour)],
         file.path(dirname(summary_out), "type_rule.tsv"), sep = "\t", quote = FALSE)
  fwrite(tr[, .(files = sum(files), real = sum(real)), by = .(ext, year, eff)],
         file.path(dirname(summary_out), "type_year.tsv"), sep = "\t", quote = FALSE)

  # The three accounts owning the most data, with their share
  own <- f[, .(real = sum(size_bytes)), by = owner][order(-real)]
  own_txt <- paste(sprintf("%s %s%%", own$owner[seq_len(min(3, nrow(own)))],
                           formatC(100 * own$real[seq_len(min(3, nrow(own)))] / max(sum(own$real), 1), format = "f", digits = 0)),
                   collapse = "; ")
  if (nrow(own) > 3) own_txt <- sprintf("%s; +%d other%s", own_txt, nrow(own) - 3, if (nrow(own) == 4) "" else "s")

  # One row of totals (no file or folder names: this goes on the lab page)
  one <- data.table(
    name = summary_name, real = sum(f$size_bytes), alloc = sum(f$alloc_bytes),
    arch = sum(f$size_bytes[f$stubbed]), files = sum(f$n), projects = nrow(x$proj),
    green = colour_sum("green"), amber = colour_sum("amber"), red = colour_sum("red"),
    owners = uniqueN(f$owner), top_owners = own_txt, last_change = format(max(f$mtime), "%Y-%m-%d"),
    rules_version = x$rules$version, built = format(now, "%Y-%m-%d %H:%M"))
  fwrite(one, summary_out, sep = "\t")
}
