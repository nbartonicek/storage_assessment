# The removal workbooks of a run collated per Lab/Team: one folder per Lab/Team with its people's
# workbooks and an overview, and a zip of each folder, ready to send. New for weekly_nf (as
# scripts/person_lists/run_person_lists.sbatch LAB made one lab's folder, and the 261129 overviews).
#
# Usage (Nextflow runs it):  python3 lab_folders.py RUN STORAGE PEOPLE_DB
#   PEOPLE_DB  the people database (data/people_db/people.tsv): its lab_team column places each account,
#              as run_person_lists.sbatch does (unix_users holds the accounts, "Unknown (ID n)" included)
# Reads   reports/<RUN>/remove_workbooks/          every owner's workbook (person_excel.py)
#         reports/<RUN>/remove_workbooks/summary/   one line per owner
# Writes  reports/<RUN>/remove_packages_by_lab/<lab>/   the workbooks of its people and
#                                                       <lab>_overview_<RUN>.tsv, largest first
#         reports/<RUN>/remove_packages_by_lab/<lab>.zip
#         reports/<RUN>/remove_packages_by_lab/labs_<RUN>.tsv   one line per Lab/Team
# An account in the people database with no lab_team goes to no_lab_team; one not in it at all (service
# and instrument accounts, accounts the database doesn't know) to not_in_people_db. An account listed
# under several Lab/Teams goes to each. The overview adds the removable TB of the previous weekly run
# (test runs: the previous test run) when it has summaries. Reads only the workbooks and tables.

import csv, sys, os, re, shutil, zipfile, collections

# Arguments and folders
if len(sys.argv) != 4: sys.exit("Usage: python3 lab_folders.py RUN STORAGE PEOPLE_DB")
run, storage, people_db = sys.argv[1:4]
rep = os.path.join(storage, "reports")
wbdir = os.path.join(rep, run, "remove_workbooks"); sumdir = os.path.join(wbdir, "summary")
outdir = os.path.join(rep, run, "remove_packages_by_lab")
for d in (wbdir, sumdir):
    if not os.path.isdir(d): sys.exit(f"ERROR: not found: {d} (the workbooks step comes first)")
if not os.path.isfile(people_db): sys.exit(f"ERROR: not found: {people_db}")

# A folder name from a Lab/Team name, as run_person_lists.sbatch makes it ("Molecular Pathology" ->
# molecular_pathology)
def slug(s): return re.sub(r"[^a-z0-9]+", "_", s.lower()).strip("_")

# Every owner's summary line (one file per owner)
def summaries(d):
    rows = []
    for f in sorted(os.listdir(d)):
        if f.startswith("._") or not f.endswith(".tsv"): continue
        rows += list(csv.DictReader(open(os.path.join(d, f), newline=""), delimiter="\t"))
    return rows
owners = summaries(sumdir)
if not owners: sys.exit(f"ERROR: no workbook summaries in {sumdir}")

# Account -> Lab/Teams, from the people database
lab_of = collections.defaultdict(set)
for r in csv.DictReader(open(people_db, newline=""), delimiter="\t"):
    for u in (r.get("unix_users") or "").split(","):
        if u.strip(): lab_of[u.strip()].add((r.get("lab_team") or "").strip() or "no_lab_team")

# The previous run with workbook summaries (weekly runs only, or test runs only for a test run), for
# the change in removable TB
is_test = "_" in run
prev = sorted(d for d in os.listdir(rep) if re.fullmatch(r"[0-9]{6}(_[A-Za-z0-9]+)?", d) and d < run
              and ("_" in d) == is_test and os.path.isdir(os.path.join(rep, d, "remove_workbooks", "summary")))
prev = prev[-1] if prev else None
before = {r["account"]: r["removable_TB"] for r in summaries(os.path.join(rep, prev, "remove_workbooks", "summary"))} if prev else {}

# Each owner into the folder of each of their Lab/Teams
labs = collections.defaultdict(list)
for o in owners:
    for lab in sorted(lab_of.get(o["account"], {"not_in_people_db"})):
        labs[lab].append(o)

# One folder per Lab/Team: its workbooks (old ones of this run that no longer belong are removed), the
# overview, then the zip
os.makedirs(outdir, exist_ok=True)
lab_rows = []
for lab, rows in sorted(labs.items()):
    s = slug(lab); d = os.path.join(outdir, s); os.makedirs(d, exist_ok=True)
    rows.sort(key=lambda r: -float(r["removable_TB"]))
    keep = {r["workbook"] for r in rows}
    for f in os.listdir(d):
        if f.endswith(f"_removals_{run}.xlsx") and f not in keep: os.remove(os.path.join(d, f))
    for r in rows: shutil.copy2(os.path.join(wbdir, r["workbook"]), os.path.join(d, r["workbook"]))
    cols = ["name", "account", "files", "removable_TB", "on_disk_TB", "only_on_tape_TB", "check_first_TB", "mainly", "workbook"]
    if prev: cols.append(f"removable_TB_{prev}")
    ov = os.path.join(d, f"{s}_overview_{run}.tsv")
    with open(ov, "w", newline="") as fh:
        w = csv.writer(fh, delimiter="\t", lineterminator="\n"); w.writerow(cols)
        for r in rows: w.writerow([r[c] for c in cols[:9]] + ([before.get(r["account"], "")] if prev else []))
    z = os.path.join(outdir, f"{s}.zip")
    with zipfile.ZipFile(z + ".tmp", "w", zipfile.ZIP_DEFLATED) as zf:
        zf.write(ov, os.path.join(s, os.path.basename(ov)))
        for r in rows: zf.write(os.path.join(d, r["workbook"]), os.path.join(s, r["workbook"]))
    os.replace(z + ".tmp", z)
    lab_rows.append([lab, s, len(rows), f"{sum(float(r['removable_TB']) for r in rows):.3f}",
                     f"{sum(float(r['check_first_TB']) for r in rows):.3f}"])

# One line per Lab/Team, largest first
with open(os.path.join(outdir, f"labs_{run}.tsv"), "w", newline="") as fh:
    w = csv.writer(fh, delimiter="\t", lineterminator="\n")
    w.writerow(["lab_team", "folder", "people", "removable_TB", "check_first_TB"])
    for r in sorted(lab_rows, key=lambda r: -float(r[3])): w.writerow(r)
print(f"{len(owners)} workbooks in {len(lab_rows)} Lab/Team folders in {outdir}" + (f"; change against run {prev}" if prev else ""))
