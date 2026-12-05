# Stream one scan (01b / 20a columns: size, alloc_blocks, mtime, inode, nlinks, owner, path) and
# print totals per owner x mtime year x file type x size class x archived. Reads the scan file only.
# Variables: TARGET, GROUP, UNIT (labels written on every row), BAD (file for unreadable-line count).
# Output columns: target group unit owner year ext size_class stubbed files bytes alloc_bytes
#   stubbed  1 = archived stub (>= 64 KiB, < 10 % allocated), as in storage_data.R and 03a_check_recall_one.sh
#   ext      last suffix, lower case; two parts for compressed files (fastq.gz); (none) or (other)
# Hard links are counted once within the scan. A path holding a tab is rejoined.
BEGIN { FS = "\t"; OFS = "\t" }
NR == 1 { next }
NF < 7 || $1 !~ /^[0-9]+$/ { bad++; next }
{
  if ($5 > 1) { if ($4 in ino) next; ino[$4] = 1 }
  p = $7; for (i = 8; i <= NF; i++) p = p "\t" $i
  n = split(p, a, "/"); b = tolower(a[n])

  # File type from the name
  m = split(b, x, ".")
  if (m < 2 || (m == 2 && x[1] == "")) ext = "(none)"
  else if (x[m] ~ /^(gz|bz2|xz|zst|zip)$/ && m > 2) ext = x[m-1] "." x[m]
  else ext = x[m]
  if (ext != "(none)" && (length(ext) > 16 || ext !~ /^[a-z0-9_.+-]+$/)) ext = "(other)"

  # Size class, archived state and year last modified (approximate calendar year, any awk)
  s = $1 + 0
  sc = s < 1048576 ? "a <1 MiB" : s < 104857600 ? "b 1-100 MiB" : s < 1073741824 ? "c 100 MiB-1 GiB" : s < 10737418240 ? "d 1-10 GiB" : "e >10 GiB"
  st = (s >= 65536 && $2 * 512 < 0.10 * s) ? 1 : 0
  yr = 1970 + int($3 / 31556952)
  ow = $6; if (ow == "") ow = "(not recorded)"; else if (ow ~ /^[0-9]+$/) ow = "Unknown (ID " ow ")"

  k = ow SUBSEP yr SUBSEP ext SUBSEP sc SUBSEP st
  F[k]++; B[k] += s; A[k] += $2 * 512
}
END {
  for (k in F) { split(k, y, SUBSEP); print TARGET, GROUP, UNIT, y[1], y[2], y[3], y[4], y[5], F[k], sprintf("%.0f", B[k]), sprintf("%.0f", A[k]) }
  if (BAD != "") print bad + 0 > BAD
}
