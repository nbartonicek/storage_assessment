# Frozen copy for weekly_nf (from scripts/person_lists/01_person_excel.py), for a batch of owners.
# Changed here: several owners in one run, with the list of every removal-listed path read once per
# batch (the original read every package once per person); the person's file list is found through the
# pages list (an account the cluster no longer knows, "Unknown (ID n)", has its pages under n), on its
# Total tab or, for someone with files on one volume only, that volume's tab (the original always read
# "total" and failed without it); no "Scratch now" sheet (that sheet shows a newer run's /scratch, and
# the weekly packages already hold this run's); file names hold only plain characters; and a one-line
# summary per person for the Lab/Team overviews (lab_folders.py). Sheets and rules are unchanged.
#
# Usage (Nextflow runs it):  python3 person_excel.py RUN STORAGE OUT_DIR SUMMARY_DIR package [package ...]
#   package  a folder of reports/<RUN>/remove_packages (the owner, or Unknown__ID_n_)
# Writes OUT_DIR/<Name>_removals_<RUN>.xlsx and SUMMARY_DIR/<package>.tsv. A workbook newer than its
# package is kept. Reads the packages and the owners' page file lists only: nothing is recalled.

import csv, sys, os, re, collections
from openpyxl import Workbook
from openpyxl.styles import Font, Alignment, PatternFill, Border, Side
from openpyxl.utils import get_column_letter
import gzip

# Arguments and folders
if len(sys.argv) < 6: sys.exit("Usage: python3 person_excel.py RUN STORAGE OUT_DIR SUMMARY_DIR package [package ...]")
run, storage, out, sumdir = sys.argv[1:5]; packages = sys.argv[5:]
pk = os.path.join(storage, "reports", run, "remove_packages")
pages = os.path.join(storage, "reports", run, "owner_pages")
os.makedirs(out, exist_ok=True); os.makedirs(sumdir, exist_ok=True)
csv.field_size_limit(10 ** 9)

# Package folder -> account (remove_packages_by_owner.tsv), and account -> page folder (owners.tsv)
accounts = {r["package"]: r["owner"] for r in csv.DictReader(open(os.path.join(pk, "remove_packages_by_owner.tsv"), newline=""), delimiter="\t")}
page_dir = {r["owner"]: r["dir"] for r in csv.DictReader(open(os.path.join(pages, "owners.tsv"), newline=""), delimiter="\t")}

# The owner's full file list: the Total tab of their pages, or their one volume's tab
def cart_of(account):
    m = re.fullmatch(r"Unknown \(ID ([0-9]+)\)", account)
    key = m.group(1) if m else account
    if key not in page_dir: raise RuntimeError(f"{account} has no pages in {pages}/owners.tsv")
    d = os.path.join(pages, page_dir[key])
    tabs = [r["label"] for r in csv.DictReader(open(os.path.join(d, "tabs.tsv"), newline=""), delimiter="\t")]
    tab = "total" if "total" in tabs else (tabs[0] if len(tabs) == 1 else None)
    if tab is None: raise RuntimeError(f"{account}: no total tab among {tabs} in {d}")
    f = os.path.join(d, tab, "cart_files.tsv.gz")
    if not os.path.isfile(f): raise RuntimeError(f"{account}: no file list {f} (were the pages built?)")
    return f

# Every path on any removal list, to find kept copies that are themselves listed (once per batch)
listed = set()
for o in os.listdir(pk):
    f = os.path.join(pk, o, "files_to_remove.csv")
    if o.startswith("._") or not os.path.isfile(f): continue
    try:
        with open(f, newline="") as fh:
            for x in csv.DictReader(fh):
                if x["what"] != "QC copy of a BAM": listed.add(x["path"])
    except OSError as e:
        print(f"WARNING: could not read {o}'s package ({e}); its files are not checked as kept copies")

# One owner's workbook (the original script's body, unchanged apart from the file list and the end)
def build(owner):
    rows = list(csv.DictReader(open(os.path.join(pk, owner, "files_to_remove.csv"), newline="")))
    account = accounts[owner]
    # The person's name from the README's first line "... - account (Name)"; an account with no name
    # there (root, service accounts) keeps the account (the original failed on those)
    m = re.match(r".* - .*? \((.*)\)\s*$", open(os.path.join(pk, owner, "README.txt")).readline())
    name = m.group(1) if m else owner

    # Folders holding a later (recalibrated) BAM, from the person's full file list: a duplicate-marked BAM
    # there is superseded; elsewhere it is the final BAM
    later = set()
    cart = cart_of(account)
    with gzip.open(cart, "rt", newline="") as fh:
        for x in csv.DictReader(fh, delimiter="\t"):
            p = x["path"]
            if p.endswith(".bam") and ".recal" in os.path.basename(p): later.add(os.path.dirname(p))

    # Sort each row into a sheet, or out of the list with the reason
    SHEETS = ["FASTQ copies", "Superseded BAMs", "BAM copies", "SAM files", "Nextflow work", "Other copies", "Pipeline and temp files", "Check first"]
    sheet = collections.defaultdict(list); dropped = collections.Counter(); seen = set()
    for x in rows:
        p, w, k = x["path"], x["what"], x["kept_copy"]; b = float(x["size_bytes"])
        if p in seen: dropped["listed twice"] += b; continue
        seen.add(p)
        if w.startswith("Extra copy") and not k: dropped["matched to itself"] += b; continue
        if k and k in listed: dropped["kept copy also on a removal list"] += b; continue
        if w == "QC copy of a BAM" and not (".dups_marked" in os.path.basename(p) and ".recal" not in os.path.basename(p)
                                            and os.path.dirname(p) in later):
            dropped["final BAM (not a QC copy)"] += b; continue
        # Validation / UAT runs of clinical assays may have to be kept (accreditation): check first
        if any(p.startswith(a) for a in ("/pathology/NGS/Samples/Validation/", "/pathology/NGS/Samples/UAT/", "/pathology/NGS/Samples/Molpath/")):
            x = dict(x, check_first=(x["check_first"] + "; " if x["check_first"] else "") + "clinical assay validation or diagnostic area: confirm it need not be kept")
        if x["check_first"]: s = "Check first"
        elif w == "Extra copy (FASTQ)": s = "FASTQ copies"
        elif w == "QC copy of a BAM": s = "Superseded BAMs"
        elif w.startswith("Extra copy (") and "bam" in w.lower(): s = "BAM copies"
        elif w == "SAM file": s = "SAM files"
        elif w.startswith("Nextflow work") or w == "Extra copy (nextflow work)": s = "Nextflow work"
        elif w.startswith("Extra copy"): s = "Other copies"
        else: s = "Pipeline and temp files"
        sheet[s].append(x)

    # Styles: Arial, bold header, thin lines
    ARIAL = "Arial"; bold = Font(name=ARIAL, bold=True); plain = Font(name=ARIAL); big = Font(name=ARIAL, bold=True, size=13)
    fill = PatternFill("solid", fgColor="DDE5EE"); thin = Side(style="thin", color="B0B0B0")
    wb = Workbook(); summ = wb.active; summ.title = "Summary"
    HEAD = ["Path", "Size (GB)", "Last changed", "Where", "What", "Why it can go", "Check first", "Kept copy (stays)", "Kept copy date"]
    KEYS = ["path", "size_GB", "last_changed", "where", "what", "reason", "check_first", "kept_copy", "kept_copy_date"]
    WHY = {"FASTQ copies": "The same FASTQ (same name and exact size) is kept elsewhere, mostly in the sequencing archive; the copy that stays is given.",
           "Superseded BAMs": "Duplicate-marked BAMs with a recalibrated BAM made from them in the same folder.",
           "BAM copies": "The same BAM (same name and exact size) is kept elsewhere; the copy that stays is given.",
           "SAM files": "Uncompressed alignments: a BAM or the FASTQ can stand in for them.",
           "Nextflow work": "Intermediate files of finished Nextflow runs (work folders), and copies of them.",
           "Other copies": "Other files (1 GB+) kept elsewhere under the same name and size.",
           "Pipeline and temp files": "Cromwell working files, temporary alignments, Cell Ranger internals, caches.",
           "Check first": "Any of the above, in a project changed within the last 6 months (a pipeline may still be running), or in a clinical validation, UAT or diagnostic area (may have to be kept)."}

    # One sheet per kind: rows largest first, sizes in GB, a total row
    for s in SHEETS:
        rs = sorted(sheet.get(s, []), key=lambda x: -float(x["size_bytes"]))
        if not rs: continue
        ws = wb.create_sheet(s)
        ws.cell(1, 1, f"{s}: {WHY[s]}").font = bold
        for j, h in enumerate(HEAD, 1):
            c = ws.cell(3, j, h); c.font = bold; c.fill = fill; c.border = Border(bottom=thin)
        for i, x in enumerate(rs, 4):
            for j, k in enumerate(KEYS, 1):
                v = x.get(k, "")
                c = ws.cell(i, j, float(v) if k == "size_GB" and v else v); c.font = plain
            ws.cell(i, 2).number_format = "#,##0.0"
        last = 3 + len(rs)
        c = ws.cell(last + 1, 1, f"Total: {len(rs)} files"); c.font = bold
        c = ws.cell(last + 1, 2, f"=SUM(B4:B{last})"); c.font = bold; c.number_format = "#,##0.0"
        for j, wd in enumerate([110, 11, 12, 13, 26, 50, 30, 100, 13], 1): ws.column_dimensions[get_column_letter(j)].width = wd
        ws.freeze_panes = "B4"; ws.auto_filter.ref = f"A3:I{last}"

    # Summary: per sheet, files and TB (formulas over the sheets), on disk and on tape, and what was left out
    summ.cell(1, 1, f"Files suggested for removal: {name} ({owner}), storage scan {run}").font = big
    summ.cell(2, 1, "Nothing has been deleted. Check the kept copy before removing a copy. Deleting a file that is only on tape does not recall it: delete, never copy, open or compress it.").font = plain
    for j, h in enumerate(["Sheet", "What it is", "Files", "TB", "On disk (TB)", "Only on tape (TB)"], 1):
        c = summ.cell(4, j, h); c.font = bold; c.fill = fill
    r = 5
    for s in SHEETS:
        rs = sheet.get(s, [])
        if not rs: continue
        n = len(rs) + 3
        summ.cell(r, 1, s).font = bold; summ.cell(r, 2, WHY[s]).font = plain
        summ.cell(r, 3, f"=COUNTA('{s}'!A4:A{n})").font = plain
        c = summ.cell(r, 4, f"=SUM('{s}'!B4:B{n})/1000"); c.number_format = "0.0"
        c = summ.cell(r, 5, f"=SUMIF('{s}'!D4:D{n},\"on disk\",'{s}'!B4:B{n})/1000"); c.number_format = "0.0"
        c = summ.cell(r, 6, f"=SUMIF('{s}'!D4:D{n},\"only on tape\",'{s}'!B4:B{n})/1000"); c.number_format = "0.0"
        r += 1
    summ.cell(r, 1, "Total").font = bold
    for j in (3, 4, 5, 6):
        col = get_column_letter(j); c = summ.cell(r, j, f"=SUM({col}5:{col}{r - 1})"); c.font = bold; c.number_format = "#,##0" if j == 3 else "0.0"
    r += 2
    summ.cell(r, 1, "Left out of the earlier list").font = bold; r += 1
    for k, v in dropped.most_common():
        summ.cell(r, 1, k).font = plain; c = summ.cell(r, 4, v / 1e12); c.number_format = "0.0"; c.font = plain; r += 1
    for j, wd in enumerate([26, 90, 10, 10, 13, 16], 1): summ.column_dimensions[get_column_letter(j)].width = wd
    for row in summ.iter_rows(min_row=5, max_row=r):
        row[1].alignment = Alignment(wrap_text=True, vertical="top")

    # The workbook, under a name of plain characters
    safe = re.sub(r"[^A-Za-z0-9._-]+", "_", name).strip("_") or owner
    f = os.path.join(out, f"{safe}_removals_{run}.xlsx"); wb.save(f)
    print(f"{name}: " + "; ".join(f"{s} {len(sheet[s])} files {sum(float(x['size_bytes']) for x in sheet[s]) / 1e12:.1f} TB" for s in SHEETS if sheet.get(s)))
    print("left out: " + "; ".join(f"{k} {v / 1e12:.1f} TB" for k, v in dropped.most_common()))
    print("Wrote", f)

    # One line for the Lab/Team overview, as the 261129 overviews: removable = every sheet but "Check
    # first" (on disk / only on tape of that), Check first apart, and the largest kind
    tb = lambda rs: sum(float(x["size_bytes"]) for x in rs) / 1e12
    allr = [x for s in SHEETS if s != "Check first" for x in sheet.get(s, [])]
    main = max((s for s in SHEETS if s != "Check first" and sheet.get(s)), key=lambda s: tb(sheet[s]), default="")
    with open(os.path.join(sumdir, owner + ".tsv"), "w") as fh:
        fh.write("package\taccount\tname\tworkbook\tfiles\tremovable_TB\ton_disk_TB\tonly_on_tape_TB\tcheck_first_TB\tmainly\n")
        fh.write("\t".join([owner, account, name, os.path.basename(f), str(len(allr)), f"{tb(allr):.3f}",
                            f"{tb([x for x in allr if x['where'] == 'on disk']):.3f}",
                            f"{tb([x for x in allr if x['where'] == 'only on tape']):.3f}",
                            f"{tb(sheet.get('Check first', [])):.3f}",
                            f"{main} {tb(sheet[main]):.1f}" if main else ""]) + "\n")

# Every owner of the batch; one that fails is named and the others carry on, then the batch fails
failed = []
for owner in packages:
    src_csv = os.path.join(pk, owner, "files_to_remove.csv"); summ_f = os.path.join(sumdir, owner + ".tsv")
    if os.path.isfile(summ_f) and os.path.getmtime(summ_f) > os.path.getmtime(src_csv):
        print(f"{owner}: workbook up to date"); continue
    try:
        build(owner)
    except Exception as e:
        print(f"ERROR: {owner}: {type(e).__name__}: {e}", file=sys.stderr); failed.append(owner)
if failed: sys.exit(f"ERROR: {len(failed)} workbook(s) failed: {', '.join(failed)}")
