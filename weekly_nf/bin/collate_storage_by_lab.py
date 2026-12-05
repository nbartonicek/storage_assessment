#!/usr/bin/env python3
"""
Collate one full-scan run by person and by Lab/Team.

Inputs (no LDAP, no password; safe to re-run after editing the tables):
  reports/<RUN>/tables/aggregate.tsv.gz   bytes per target x group x unit x owner (04_analyse)
  data/people/<RUN>/people.tsv            owner -> AD person, department, manager's department
  lab_heads.tsv                           lab heads, to turn "Dawson SJ" into "Sarah-Jane Dawson lab"
  storage_areas.tsv                       target/group -> lab | facility | personal | other (+ Team)
  department_map.tsv                      your corrections: AD department -> Lab/Team
  group_map.tsv                           optional: unix group -> Lab/Team, for groups not named like a folder
  person_overrides.tsv                    manual Lab/Team for people the data can't place

A person's Lab/Team, first rule that applies (column lab_source):
  1. override            person_overrides.tsv
  2. department          their AD department, e.g. "Laboratory Research (Dawson SJ)"
  3. lab_group           a unix lab group (`id -Gn`), e.g. johnstone_lab -> Johnstone lab. A group
                         maps to the Lab/Team of the storage folder with the same name, or via
                         group_map.tsv. Several lab groups: the one whose folders hold >= 80% of
                         their lab/facility-folder data, else the next rules
  4. service_account     root, svc_*, sequencers, robots, accounts managed by IMCT (IT)... with no
                         usable department of their own: the Team of the area holding most of their data
  5. manager_department  generic department: their direct manager's department (for students this
                         is Research Education, so it rarely applies)
  6. file_location_NN%   >= 80% of their lab/facility-folder data is in one Lab/Team's folders (only if
                         those folders hold >= 10% and >= 1 GiB of all their data)
  7. unassigned          (lab_groups_ambiguous when several lab groups could not be told apart)
Joint Dawson: people in both Dawson lab groups, or only in dawson_lab, go to "Dawson labs (joint)";
the shared dawson_genomics folder also counts as that joint Team.
The AD manager chain is NOT used: at Peter Mac it runs up through research management,
so it ends at a lab head for core staff, students and robot accounts alike.

Outputs:
  reports/<RUN>/people_by_lab/tables/people_by_area.tsv   person x storage area (internal: has names)
  reports/<RUN>/people_by_lab/tables/people_totals.tsv         one row per person (internal: has names)
  reports/<RUN>/people_by_lab/tables/departments_seen.tsv      every department and what it became (to review)
  reports/<RUN>/people_by_lab/tables/groups_seen.tsv           every unix group of the owners, members, TiB and its Lab/Team
  reports/<RUN>/people_by_lab/tables/hr_list.csv               every named person no rule places (owners and folder holders), for HR
  reports/<RUN>/people_by_lab/tables/folder_view_lab_area.tsv   Lab/Team x area, with --by-folder-teams
                                      (Core Bioinformatics) data counted to the lab whose folder holds it
  reports/<RUN>/people_by_lab/tables/rule_colours.tsv   green/amber/red per owner and volume, from the\n                                      per-owner pages (scripts/owner_pages_v2), when built\n  reports/<RUN>/tables/by_lab_area.tsv   Lab/Team x storage area (shareable: no individual people)

Reads only tables. Never touches the scanned folders, so nothing can be recalled.
"""

import argparse
import csv
import gzip
import os
import re
import sys
import unicodedata
from collections import Counter, defaultdict

# Where this script lives, and the storage project two levels up
HERE = os.path.dirname(os.path.abspath(__file__))
# Frozen copy for weekly_nf (from scripts/users/collate_storage_by_lab.py): the storage folder comes from
# the STORAGE environment variable (set by Nextflow); everything else is unchanged
STORAGE = os.environ.get("STORAGE") or sys.exit("ERROR: set STORAGE to the storage project folder")
# Tables you edit live in data/lists; outputs never go next to the scripts
LISTS = os.path.join(STORAGE, "data", "lists")

# Folder evidence only counts when it is a real part of the person's data: at least this share
# of all their bytes, and at least this many bytes, must be in lab/facility folders
LOCATION_MIN_FRACTION = 0.10
LOCATION_MIN_BYTES = 1024 ** 3        # 1 GiB
# Share of a person's lab/facility-folder bytes that must sit in ONE Lab/Team's folders
LOCATION_SHARE = 0.80
TIB = 1024 ** 4
# Labels for data without a Lab/Team (same in every table and report)
UNASSIGNED_SVC = "Unassigned (service accounts)"
ORPHANED = "Orphaned (no group leader)"

# Departments (or the part in brackets) that say nothing about the lab
GENERIC = {"laboratory research", "research", "research students", "research education",
           "general manager laboratory research", "cancer research division",
           "office of cancer research"}

# Service / system accounts: unix UID below this, or one of these name/title patterns
SERVICE_UID_MAX = 2000
SERVICE_NAME = re.compile(r"^(root|svc_.*|test_.*|.*sequencer.*|bioinf|avenio|res_.*)$", re.I)
SERVICE_TITLE = re.compile(r"robot|service account|instrument", re.I)


# ---------------------------------------------------------------------------
# Command line options
# ---------------------------------------------------------------------------
def parse_args():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("run", help="Full-scan run, e.g. 261118")
    p.add_argument("--aggregate", help="Default: reports/<RUN>/tables/aggregate.tsv.gz")
    p.add_argument("--people", help="Default: data/people/<RUN>/people.tsv")
    p.add_argument("--lab-heads", default=os.path.join(LISTS, "lab_heads.tsv"))
    p.add_argument("--areas", default=os.path.join(LISTS, "storage_areas.tsv"))
    p.add_argument("--departments", default=os.path.join(LISTS, "department_map.tsv"))
    p.add_argument("--overrides", default=os.path.join(LISTS, "person_overrides.tsv"))
    p.add_argument("--groups", default=os.path.join(LISTS, "group_map.tsv"))
    p.add_argument("--by-folder-teams", nargs="*", default=["Core Bioinformatics"],
                   help="Folder view: data of these Teams' people is counted to the Lab/Team whose "
                        "folder holds it (default: Core Bioinformatics)")
    p.add_argument("--hr-min-tib", type=float, default=0.0,
                   help="HR list: leave out scan owners holding less than this many TiB (default 0: everyone)")
    p.add_argument("--outdir", help="Internal outputs. Default: reports/<RUN>/people_by_lab/tables")
    p.add_argument("--shared-out", help="Shareable lab table. Default: reports/<RUN>/tables/by_lab_area.tsv")
    return p.parse_args()


# ---------------------------------------------------------------------------
# Small helpers: read/write TSV (skipping '#' comments), normalise names
# ---------------------------------------------------------------------------
def read_tsv(path):
    with open(path, newline="") as fh:
        lines = [l for l in fh if l.strip() and not l.startswith("#")]
    return list(csv.DictReader(lines, delimiter="\t"))


def write_tsv(path, header, rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="") as fh:
        # Plain \n line ends: csv.writer's default \r\n left a carriage return on the last column (Lab/Team names)
        w = csv.writer(fh, delimiter="\t", lineterminator="\n")
        w.writerow(header)
        w.writerows(rows)


def norm(s):
    s = unicodedata.normalize("NFKD", s or "").encode("ascii", "ignore").decode()
    return re.sub(r"\s+", " ", re.sub(r"[^a-z ]", " ", s.lower())).strip()


# ---------------------------------------------------------------------------
# Sum the scan table to owner x target x group (files, bytes, on-disk, archived)
# ---------------------------------------------------------------------------
def load_aggregate(path):
    tot = defaultdict(lambda: [0, 0, 0, 0])      # files, bytes, alloc_bytes, archived_bytes
    by_unit = defaultdict(lambda: [0, 0])         # (owner, target, group, unit) -> bytes, archived
    with gzip.open(path, "rt") as fh:
        hdr = next(fh).rstrip("\n").split("\t")
        col = {c: i for i, c in enumerate(hdr)}
        rows = [line.rstrip("\n").split("\t") for line in fh]
    # The same share is mounted twice on the cluster: /oshlack_lab and /team_folders/oshlack_lab
    # are the same data (A. Lonsdale, 2026-11-19). A /team_folders/<x> folder is skipped when
    # the share /<x> is also in the scan, so each share counts once, under its top-level name.
    targets = {f[col["target"]] for f in rows}
    dup = {f[col["unit"]] for f in rows if f[col["target"]] == "team_folders" and f[col["unit"]] in targets}
    skipped = defaultdict(int)
    for f in rows:
        if f[col["target"]] == "team_folders" and f[col["unit"]] in dup:
            skipped[f[col["unit"]]] += int(f[col["bytes"]])
            continue
        t = tot[(f[col["owner"]], f[col["target"]], f[col["group"]])]
        t[0] += int(f[col["files"]])
        t[1] += int(f[col["bytes"]])
        t[2] += int(f[col["alloc_bytes"]])
        if f[col["stubbed"]] == "1":            # archived on tape
            t[3] += int(f[col["bytes"]])
        u = by_unit[(f[col["owner"]], f[col["target"]], f[col["group"]], f[col["unit"]])]
        u[0] += int(f[col["bytes"]])
        if f[col["stubbed"]] == "1":
            u[1] += int(f[col["bytes"]])
    if skipped:
        print("Skipped duplicate mounts (counted under the top-level share): " +
              ", ".join(f"/team_folders/{k} {v / TIB:.1f} TiB" for k, v in sorted(skipped.items(), key=lambda x: -x[1])),
              file=sys.stderr)
    return tot, by_unit


# ---------------------------------------------------------------------------
# Storage area for a target/group: exact group row first, then the target's "*" row
# ---------------------------------------------------------------------------
def area_lookup(areas):
    tab = {(r["target"], r["group"]): r for r in areas}

    def get(target, group):
        return tab.get((target, group)) or tab.get((target, "*")) or \
            {"kind": "unmapped", "lab_team": "", "note": "not in storage_areas.tsv"}
    return get


# ---------------------------------------------------------------------------
# Department -> Lab/Team. Your department_map.tsv wins; otherwise an automatic rule:
#   "Laboratory Research (Dawson SJ)", "Dawson SJ Lab" -> Sarah-Jane Dawson lab (via lab_heads)
#   "Laboratory Research (Core Microscopy)"            -> Core Microscopy
#   "Laboratory Research (Trapani)" (not a listed head) -> Trapani lab
#   "Pathology Operations (Molecular Pathology)"       -> Molecular Pathology
#   generic ("Research Students", "Laboratory Research") -> None (try the manager's)
# ---------------------------------------------------------------------------
def department_resolver(lab_heads, manual):
    # Lab heads by surname, with first-name initials to split the two Dawsons
    by_surname = defaultdict(list)
    for h in lab_heads:
        first = h["lab_head"].split()[0]
        initials = "".join(p[0] for p in first.split("-")).lower()
        surname = norm(" ".join(h["lab_head"].split()[1:]))
        by_surname[surname].append((initials, norm(first), h["lab_team"]))
    fixed = {r["department"].strip(): r["lab_team"].strip() for r in manual}

    def resolve(dep):
        dep = (dep or "").strip()
        if not dep:
            return None, ""
        if dep in fixed:                                     # your correction
            return (fixed[dep] or None), "department_map"
        m = re.search(r"\(([^()]+)\)\s*$", dep)
        inner = (m.group(1) if m else dep).strip()
        inner = re.sub(r"\s+lab$", "", inner, flags=re.I).strip()
        if norm(dep) in GENERIC or norm(inner) in GENERIC:
            return None, "generic"
        words = norm(inner).split()
        # A listed lab head's surname plus at most one extra word, which must be their
        # first name or initials ("Dawson SJ", "Tony Papenfuss", "Mcarthur", "Eckersley Maslin")
        for surname, cands in by_surname.items():
            sw = surname.split()
            for i in range(len(words) - len(sw) + 1):
                if words[i:i + len(sw)] != sw:
                    continue
                rest = words[:i] + words[i + len(sw):]
                if not rest and len(cands) == 1:
                    return cands[0][2], "auto_lab_head"
                if len(rest) == 1:
                    hits = [team for ini, first, team in cands
                            if rest[0] in (ini, first) or first.startswith(rest[0])]
                    if len(hits) == 1:
                        return hits[0], "auto_lab_head"
        # Cores and named units keep their own name; a single surname becomes "<Name> lab"
        if inner.lower().startswith("core "):
            return "Core " + inner[5:].strip(), "auto_core"
        if len(inner.split()) == 1 and inner[:1].isupper():
            return f"{inner.capitalize() if inner.isupper() else inner} lab", "auto_surname"
        return inner, "auto_unit"
    return resolve


# ---------------------------------------------------------------------------
# Unix group name -> lab, from lab heads' surnames:
#   loi_lab -> Loi lab; dawson_m_lab -> Mark Dawson lab; dawson_s_lab -> Sarah-Jane Dawson lab;
#   eckersleymaslin -> Eckersley-Maslin lab; hogan_lab_bioinf -> Hogan lab;
#   goode_lab (not a listed head) -> Goode lab.
# Left unmapped (None): dawson_lab (two Dawsons), campbell_gorringe_lab (two labs), and groups
# that are not lab groups (vcfg_users, bioinf-core, rstudio...): facility *user* groups list
# people who use a facility, not its staff.
# ---------------------------------------------------------------------------
def lab_group_resolver(lab_heads):
    heads = defaultdict(list)                            # compact surname -> [(first, initials, team)]
    for h in lab_heads:
        first = h["lab_head"].split()[0].lower()
        initials = "".join(x[0] for x in first.split("-"))
        surname = re.sub(r"[^a-z]", "", " ".join(h["lab_head"].split()[1:]).lower())
        heads[surname].append((first, initials, h["lab_team"]))

    def resolve(group):
        g = group.lower()
        m = re.match(r"^([a-z]+(?:_[a-z]+)?)_(?:lab|team)(?:_[a-z]+)?$", g)
        base = m.group(1) if m else g
        words = base.split("_")
        # surname alone ("loi", "eckersleymaslin"), or surname + one initial ("dawson_m")
        cands = heads.get(words[0], [])
        if len(words) == 1 and len(cands) == 1:
            return cands[0][2]
        if len(words) == 2 and cands:
            hits = [t for first, ini, t in cands if words[1] in (ini, first) or first.startswith(words[1])]
            if len(hits) == 1:
                return hits[0]
        # "<surname>_lab" for a lab head not on the website list
        if m and len(words) == 1 and not cands:
            return f"{words[0].capitalize()} lab"
        return None
    return resolve


# ---------------------------------------------------------------------------
# The two Dawson labs share folders (dawson_genomics) and people. Someone in both Dawson lab
# groups (or only the generic dawson_lab group) belongs to the joint Team; someone also in
# exactly one specific Dawson group belongs to that lab. Other multi-lab people stay ambiguous.
# ---------------------------------------------------------------------------
DAWSON = {"Mark Dawson lab", "Sarah-Jane Dawson lab"}
DAWSON_JOINT = "Dawson labs (joint)"


def joint_dawson(teams):
    teams = set(teams)
    if DAWSON <= teams:
        teams = (teams - DAWSON) | {DAWSON_JOINT}
    if DAWSON_JOINT in teams and teams & DAWSON:
        teams.discard(DAWSON_JOINT)
    return sorted(teams)


# ---------------------------------------------------------------------------
# Service / system account? (unix UID, account name, or AD title)
# ---------------------------------------------------------------------------
def is_service(owner, p):
    uid = p.get("unix_uid", "")
    if uid.isdigit() and int(uid) < SERVICE_UID_MAX:
        return True
    # An account whose AD manager sits in IMCT (IT) is an instrument/service account
    if p.get("manager_department", "").startswith("IMCT"):
        return True
    return bool(SERVICE_NAME.match(owner) or SERVICE_TITLE.search(p.get("title", "")))


# ---------------------------------------------------------------------------
# Override lookup: match on unix user, display name, Windows name or e-mail local part
# ---------------------------------------------------------------------------
def override_for(owner, p, overrides):
    names = {owner, p.get("display_name", ""), p.get("samaccountname", ""),
             p.get("mail", "").split("@")[0]}
    names = {n.lower() for n in names if n}
    for o in overrides:
        m = o["match"].strip().lower()
        parts = m.split()
        alt = parts[-1] + "".join(parts[:-1]) if len(parts) > 1 else m   # "First Last" -> "lastfirst"
        if m in names or alt in names:
            return o["lab_team"]
    return None


# ---------------------------------------------------------------------------
# Main: assign each owner, then write person x area, person totals and Lab/Team x area
# ---------------------------------------------------------------------------
def main():
    a = parse_args()
    agg = a.aggregate or os.path.join(STORAGE, "reports", a.run, "tables", "aggregate.tsv.gz")
    outdir = a.outdir or os.path.join(STORAGE, "reports", a.run, "people_by_lab", "tables")
    a.people = a.people or os.path.join(STORAGE, "data", "people", a.run, "people.tsv")
    shared = a.shared_out or os.path.join(STORAGE, "reports", a.run, "tables", "by_lab_area.tsv")
    for p in (agg, a.people, a.lab_heads, a.areas, a.overrides):
        if not os.path.exists(p):
            sys.exit(f"ERROR: {p} not found")

    # Inputs
    tot, by_unit = load_aggregate(agg)
    people = {r["key"]: r for r in read_tsv(a.people) if "owner" in r["key_type"]}
    area = area_lookup(read_tsv(a.areas))
    overrides = read_tsv(a.overrides)
    manual = read_tsv(a.departments) if os.path.exists(a.departments) else []
    resolve = department_resolver(read_tsv(a.lab_heads), manual)
    owners = {o for o, _, _ in tot}

    # Unix group -> Lab/Team: a group named like a lab/facility storage folder takes that
    # folder's Lab/Team; group_map.tsv adds or corrects (empty lab_team = not a lab group)
    group_team = {r["target"]: r["lab_team"] for r in read_tsv(a.areas)
                  if r["group"] == "*" and r["kind"] in ("lab", "facility") and r.get("lab_team")}
    group_how = {g: "storage_folder" for g in group_team}
    if os.path.exists(a.groups):
        for r in read_tsv(a.groups):
            group_team[r["group"].strip()] = (r.get("lab_team") or "").strip()
            group_how[r["group"].strip()] = "group_map"
    lab_group_team = lab_group_resolver(read_tsv(a.lab_heads))
    if people and "unix_groups" not in next(iter(people.values())):
        print("WARNING: people.tsv has no unix_groups column: re-run map_users_to_leaders.py "
              "so students can be placed by their lab group.", file=sys.stderr)
    # Every group seen gets a Lab/Team: folder name or group_map.tsv first, then the
    # automatic lab-head-surname rule (loi_lab, dawson_m_lab, eckersleymaslin...)
    for p in people.values():
        for g in (p.get("unix_groups") or "").split(","):
            if g and g not in group_team:
                t = lab_group_team(g)
                if t:
                    group_team[g], group_how[g] = t, "auto_lab_group"

    # Owners in the scan that people.tsv doesn't know: re-run map_users_to_leaders.py --run
    missing = sorted(owners - set(people))
    if missing:
        print(f"WARNING: {len(missing)} scan owners not in people.tsv (re-run "
              f"map_users_to_leaders.py --run {a.run}): {', '.join(missing[:10])}", file=sys.stderr)
    if people and "manager_department" not in next(iter(people.values())):
        print("WARNING: people.tsv has no manager_department column: re-run "
              "map_users_to_leaders.py so students can be placed by supervisor.", file=sys.stderr)

    # Each owner's bytes per Lab/Team folder (lab and facility areas with a Team)
    folder_bytes, main_area = defaultdict(Counter), defaultdict(Counter)
    for (o, t, g), v in tot.items():
        ar = area(t, g)
        main_area[o][(t, g)] += v[1]
        if ar["kind"] in ("lab", "facility") and ar.get("lab_team"):
            folder_bytes[o][ar["lab_team"]] += v[1]

    # Lab/Team of each owner, first rule that applies
    owner_lab, dep_seen = {}, defaultdict(lambda: [None, "", 0, 0])
    for o in owners:
        p = people.get(o, {})
        dep, mdep = p.get("department", ""), p.get("manager_department", "")
        team_d, how_d = resolve(dep)
        if dep:
            s = dep_seen[dep]; s[0], s[1] = team_d, how_d; s[2] += 1
            s[3] += sum(main_area[o].values())
        ov = override_for(o, p, overrides)
        # Lab/Teams from the person's unix lab groups; with several, the one whose folders
        # clearly hold their data (>= LOCATION_SHARE of their bytes in those labs' folders)
        groups = [g for g in (p.get("unix_groups") or "").split(",") if g]
        g_teams = joint_dawson({group_team[g] for g in groups if group_team.get(g)})
        team_g = g_teams[0] if len(g_teams) == 1 else None
        if len(g_teams) > 1:
            in_g = Counter({t: folder_bytes[o][t] for t in g_teams})
            if sum(in_g.values()):
                t, b = in_g.most_common(1)[0]
                team_g = t if b / sum(in_g.values()) >= LOCATION_SHARE else None
        if ov:
            owner_lab[o] = (ov, "override")
        elif team_d:
            owner_lab[o] = (team_d, "department")
        elif team_g:
            owner_lab[o] = (team_g, "lab_group")
        # Service accounts after their own department (some real people have old low UIDs) but
        # before the manager's: an instrument account's AD manager is the IT person who runs it
        elif is_service(o, p):
            (t, g), _ = main_area[o].most_common(1)[0]
            team = area(t, g).get("lab_team", "")
            owner_lab[o] = (team, "service_account")
        elif mdep and resolve(mdep)[0]:
            owner_lab[o] = (resolve(mdep)[0], "manager_department")
        elif folder_bytes[o] and sum(folder_bytes[o].values()) >= max(
                LOCATION_MIN_BYTES, LOCATION_MIN_FRACTION * sum(main_area[o].values())):
            team, b = folder_bytes[o].most_common(1)[0]
            share = b / sum(folder_bytes[o].values())
            owner_lab[o] = (team, f"file_location_{share:.0%}") if share >= LOCATION_SHARE \
                else ("", f"file_location_mixed_{share:.0%}")
        elif len(g_teams) > 1:
            owner_lab[o] = ("", "lab_groups_ambiguous:" + "/".join(g_teams))
        else:
            owner_lab[o] = ("", "unassigned")

    # Every unix group among the owners: members, their TiB and the Lab/Team it maps to,
    # so groups not named like a folder can be added to group_map.tsv
    g_seen = defaultdict(lambda: [0, 0])
    for o in owners:
        for g in (people.get(o, {}).get("unix_groups") or "").split(","):
            if g and g != o:
                g_seen[g][0] += 1
                g_seen[g][1] += sum(main_area[o].values())
    write_tsv(os.path.join(outdir, "groups_seen.tsv"), ["group", "lab_team", "how", "owners", "TiB"],
              [[g, group_team.get(g, ""), group_how.get(g, "") if group_team.get(g) else "", n,
                round(b / TIB, 2)]
               for g, (n, b) in sorted(g_seen.items(), key=lambda x: -x[1][1])])

    # Folder view: data owned by people of --by-folder-teams (Core Bioinformatics by default)
    # is counted to the Lab/Team whose folder holds it: a lab folder -> that lab, a personal
    # folder (/researchers/<x>, /home/<x>, /scratch/users/<x>) -> the folder holder's Lab/Team,
    # a facility folder -> that facility. Elsewhere it stays with the Team, marked as such.
    all_people = {r["key"]: r for r in read_tsv(a.people)}

    def person_team(r):
        # The people rules, without file evidence: override, department, lab group, supervisor
        key = r["key"]
        ov = override_for(key, r, overrides)
        if ov:
            return ov
        t_dep = resolve(r.get("department", ""))[0]
        if t_dep:
            return t_dep
        gt = joint_dawson({group_team[g] for g in (r.get("unix_groups") or "").split(",")
                           if group_team.get(g)})
        if len(gt) == 1:
            return gt[0]
        md = r.get("manager_department", "")
        if md and not is_service(key, r) and resolve(md)[0]:
            return resolve(md)[0]
        return ""

    holder_cache = {}

    def folder_team(t, g, u):
        ar = area(t, g)
        if ar["kind"] in ("lab", "facility") and ar.get("lab_team"):
            return ar["lab_team"]
        if ar["kind"] == "personal":
            if u not in holder_cache:
                holder_cache[u] = person_team(all_people[u]) if u in all_people else ""
            return holder_cache[u]
        return ""

    # Data no Lab/Team could be found for, in two kinds: service and facility accounts (bioinf, the
    # sequencer, robots: data made by RCF and the cores) vs people who can't be placed with a
    # group leader (orphaned data)
    def unplaced(o):
        return UNASSIGNED_SVC if owner_lab[o][1] == "service_account" else ORPHANED

    reassign = set(a.by_folder_teams)
    fv = defaultdict(lambda: [set(), 0, 0])
    unit_lab = []                                   # owner x folder -> Lab/Team (folder view)
    for (o, t, g, u), v in by_unit.items():
        L = owner_lab[o][0]
        if L in reassign:
            L = folder_team(t, g, u) or f"{L} (not in a lab folder)"
        unit_lab.append([o, t, g, u, L or unplaced(o)])
        x = fv[(L or unplaced(o), t, g)]
        x[0].add(o)
        x[1] += v[0]
        x[2] += v[1]
    # Lab/Team of each owner's files in each folder (folder view), for the removal estimator
    write_tsv(os.path.join(outdir, "folder_view_owner_unit.tsv"), ["owner", "target", "group", "unit", "lab"], unit_lab)
    write_tsv(os.path.join(outdir, "folder_view_lab_area.tsv"),
              ["lab", "target", "group", "area_kind", "owners", "bytes", "archived_bytes"],
              [[L, t, g, area(t, g)["kind"], len(x[0]), x[1], x[2]]
               for (L, t, g), x in sorted(fv.items(), key=lambda y: (y[0][0], -y[1][1]))])

    # Cleanup-rule colours (rules 0.7.0) from the per-owner pages, if they have been built
    # (scripts/owner_pages_v2): one row per owner and volume, plus the owner's total.
    # Owners without pages yet are simply missing; the report says how much is covered.
    op = os.path.join(STORAGE, "reports", a.run, "owner_pages")
    colour_rows = []
    if os.path.exists(os.path.join(op, "owners.tsv")):
        for r in read_tsv(os.path.join(op, "owners.tsv")):
            d = os.path.join(op, r["dir"])
            # Owners known only by a number are "Unknown (ID n)" in the other tables
            key = r["owner"]
            if key not in owner_lab and key.isdigit() and f"Unknown (ID {key})" in owner_lab:
                key = f"Unknown (ID {key})"
            vt = os.path.join(d, "volumes.tsv")
            if not os.path.exists(vt):
                continue
            with open(vt) as fh:
                vols = [line.rstrip("\n").split("\t")[0] for line in fh if line.strip()]
            for v in vols + ["(total)"]:
                sub = "total" if v == "(total)" else v.lstrip("/").replace("/", "_")
                if v == "(total)" and len(vols) == 1:
                    sub = vols[0].lstrip("/").replace("/", "_")      # one volume: it is the total
                sf = os.path.join(d, sub, "summary.tsv")
                if os.path.exists(sf):
                    s = read_tsv(sf)[0]
                    colour_rows.append([key, v, s["real"], s["green"], s["amber"], s["red"], r["dir"]])
    write_tsv(os.path.join(outdir, "rule_colours.tsv"), ["owner", "volume", "real", "green", "amber", "red", "dir"], colour_rows)
    if colour_rows:
        print(f"Rule colours: {len({c[0] for c in colour_rows})} owners with pages", file=sys.stderr)

    # Person x area table (internal)
    rows = []
    for (o, t, g), v in sorted(tot.items(), key=lambda x: (x[0][0].lower(), -x[1][1])):
        p, ar = people.get(o, {}), area(t, g)
        rows.append([o, p.get("display_name", ""), p.get("ad_state", "not_in_people_tsv"),
                     p.get("department", ""), p.get("last_recorded_manager", ""),
                     owner_lab[o][0], owner_lab[o][1], t, g, ar["kind"], ar.get("lab_team", ""),
                     v[0], v[1], v[2], v[3], round(v[1] / TIB, 4)])
    write_tsv(os.path.join(outdir, "people_by_area.tsv"),
              ["owner", "display_name", "ad_state", "department", "last_recorded_manager",
               "lab_team", "lab_source", "target", "group", "area_kind", "area_lab_team", "files",
               "bytes", "alloc_bytes", "archived_bytes", "TiB"], rows)

    # One row per person: totals and where most of their data sits (internal)
    per = defaultdict(lambda: [0, 0, Counter()])
    for (o, t, g), v in tot.items():
        per[o][0] += v[0]
        per[o][1] += v[1]
        per[o][2][f"{t}/{g}" if g != "." else t] += v[1]
    prow = []
    for o, (n, b, where) in sorted(per.items(), key=lambda x: -x[1][1]):
        p = people.get(o, {})
        top, tb = where.most_common(1)[0]
        prow.append([o, p.get("display_name", ""), p.get("title", ""), p.get("department", ""),
                     p.get("ad_state", "not_in_people_tsv"), p.get("last_recorded_manager", ""),
                     p.get("manager_department", ""),
                     ",".join(g for g in (p.get("unix_groups") or "").split(",") if group_team.get(g)),
                     owner_lab[o][0], owner_lab[o][1], n, b,
                     round(b / TIB, 4), len(where), top, f"{tb / b:.0%}" if b else ""])
    write_tsv(os.path.join(outdir, "people_totals.tsv"),
              ["owner", "display_name", "title", "department", "ad_state", "last_recorded_manager",
               "manager_department", "lab_groups", "lab_team", "lab_source", "files", "bytes", "TiB", "n_areas",
               "top_area", "top_area_share"], prow)

    # HR list: every named person the scripts know about (scan owners AND folder holders in
    # /researchers, /home, /scratch/users), one row per person, who no rule places in a
    # Lab/Team. Service accounts and nameless IDs are left out: HR cannot help with those.
    # CSV so it opens directly in Excel; the last column is for HR to fill in.
    persons = {}
    for r in read_tsv(a.people):
        pid = r.get("samaccountname") or r.get("unix_uid") or r["key"]
        x = persons.setdefault(pid, {"rec": r, "keys": set(), "where": set(), "owners": set()})
        x["keys"].add(r["key"])
        x["where"].update(w for w in (r.get("found_in") or "").split(";") if w and not w.startswith("scan:"))
        if r["key"] in owner_lab:
            x["owners"].add(r["key"])
    hr = []
    for pid, x in persons.items():
        r = x["rec"]
        if not r.get("display_name"):
            continue
        # Placed through any of their scan accounts?
        if any(owner_lab[o][0] for o in x["owners"]) or any(owner_lab[o][1] == "service_account" for o in x["owners"]):
            continue
        # Otherwise the same people rules as for owners (override, department, lab group, supervisor)
        key = sorted(x["keys"])[0]
        groups = [g for g in (r.get("unix_groups") or "").split(",") if g]
        g_teams = joint_dawson({group_team[g] for g in groups if group_team.get(g)})
        if override_for(key, r, overrides) or resolve(r.get("department", ""))[0] or len(g_teams) == 1 \
                or (not x["owners"] and is_service(key, r)) \
                or (r.get("manager_department") and resolve(r["manager_department"])[0]):
            continue
        b = sum(per[o][1] for o in x["owners"])
        why = "; ".join(sorted({owner_lab[o][1] for o in x["owners"]})) or \
            ("in several lab groups: " + " / ".join(g_teams) if len(g_teams) > 1 else "no lab signal in AD or unix groups")
        if b < a.hr_min_tib * TIB and x["owners"]:
            continue
        hr.append([r.get("display_name", ""), r.get("samaccountname", ""),
                   ", ".join(sorted(k for k in x["keys"] if "." not in k)) or "",
                   r.get("title", ""), r.get("department", ""),
                   {"current": "current staff", "disabled": "left (account disabled)"}.get(r.get("ad_state", ""), r.get("ad_state", "")),
                   r.get("last_recorded_manager", ""), round(b / TIB, 2) if x["owners"] else "",
                   ", ".join(sorted(x["where"])), why, ""])
    hr.sort(key=lambda h: (-(h[7] or 0), h[0].lower()))
    os.makedirs(outdir, exist_ok=True)
    with open(os.path.join(outdir, "hr_list.csv"), "w", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(["Name", "Windows account", "Unix account", "Title (AD)", "Department (AD)",
                    "Status", "Manager in AD", "Data in this scan (TiB)", "Personal folders in",
                    "Why unassigned", "Lab/Team or last manager (please fill in)"])
        w.writerows(hr)

    # Every department seen and what it became, largest first: review, then correct
    # anything wrong in department_map.tsv
    write_tsv(os.path.join(outdir, "departments_seen.tsv"),
              ["department", "lab_team", "how", "owners", "TiB"],
              [[d, s[0] or "", s[1], s[2], round(s[3] / TIB, 2)]
               for d, s in sorted(dep_seen.items(), key=lambda x: -x[1][3])])

    # Lab/Team x storage area (shareable: Lab/Team names, no individual people)
    lab_area = defaultdict(lambda: [set(), 0, 0, 0])
    for (o, t, g), v in tot.items():
        x = lab_area[(owner_lab[o][0] or unplaced(o), t, g)]
        x[0].add(o)
        x[1] += v[0]
        x[2] += v[1]
        x[3] += v[3]
    write_tsv(shared, ["lab", "target", "group", "area_kind", "people", "files", "bytes", "TiB",
                       "archived_TiB"],
              [[L, t, g, area(t, g)["kind"], len(x[0]), x[1], x[2], round(x[2] / TIB, 4),
                round(x[3] / TIB, 4)]
               for (L, t, g), x in sorted(lab_area.items(), key=lambda y: (y[0][0], -y[1][2]))])

    # Console summary: owners and TiB per rule
    by_src = defaultdict(lambda: [0, 0])
    for o, (_, s) in owner_lab.items():
        k = re.sub(r"_\d+%$", "", s).split(":")[0]
        by_src[k][0] += 1
        by_src[k][1] += per[o][1]
    print(f"{len(owners)} owners, {sum(v[1] for v in per.values()) / TIB:.0f} TiB. By rule:", file=sys.stderr)
    for k, (n, b) in sorted(by_src.items(), key=lambda x: -x[1][1]):
        print(f"  {k:28s} {n:5d} owners {b / TIB:9.1f} TiB", file=sys.stderr)
    unm = sorted({(t, g) for _, t, g in tot if area(t, g)["kind"] == "unmapped"})
    if unm:
        print(f"WARNING: areas not in storage_areas.tsv: {unm}", file=sys.stderr)
    print(f"HR list: {len(hr)} named people without a Lab/Team -> {outdir}/hr_list.csv", file=sys.stderr)
    print(f"Wrote {outdir}/ (internal) and {shared} (Labs/Teams, no people)", file=sys.stderr)


if __name__ == "__main__":
    main()
