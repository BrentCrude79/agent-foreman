r"""Calibration kit: seeded-defect review cases, scored per reviewer. No model is run and no repository is changed.

Usage (python 3.9 or later, standard library only; see README.md):
  calibrate.py check --pack DIR --key FILE
  calibrate.py brief --pack DIR --case ID
  calibrate.py score --pack DIR --key FILE --reply FILE [--reply FILE ...] --reviewer NAME
                     [--seconds N] [--cost X] [--slack N] [--grades FILE] --out DIR
  calibrate.py table --out DIR [--pack DIR]

A pack is a folder with cases/<id>.md. The key file lives somewhere else and is read only by check and score.
brief never reads a key. Exit codes: 0 fine, 1 the check failed, 2 wrong use or unreadable input.
"""
import argparse
import datetime
import hashlib
import itertools
import json
import math
import os
import re
import sys
import tempfile

MAX_FILE = 4 * 1024 * 1024
MAX_CASES = 500
LINE_CAP = 2000
SEVERITIES = ("P1", "P2", "P3")
RANK = {"P1": 1, "P2": 2, "P3": 3}
DEFAULT_POINTS = {"P1": 2, "P2": 2, "P3": 1}
VERDICTS = ("real", "false_alarm")
DEFECT_FIELDS = ("id", "file", "line", "line_end", "severity", "points", "note")
TOTAL_KEYS = ("points", "max_points", "defects", "hit", "severity_right", "severity_too_low", "severity_too_high",
              "false_alarms", "extras", "ungraded", "not_answered")
EN_DASH = chr(0x2013)

# No pattern here has a quantified group, so none can blow up on reply text.
ID_RE = re.compile(r"[a-z0-9-]{1,40}\Z")
CASE_RE = re.compile(r"case\s+<?([a-z0-9-]{1,40})>?\Z", re.I)
END_RE = re.compile(r"end\s*case\Z", re.I)
SLUG_RE = re.compile(r"[^a-z0-9]+")

BAD = object()  # a line that is meant as FOUND but cannot be read

BRIEF = """You are reviewing one piece of code. Find the real defects in it.
Report only what you can point to in the case text below. Do not guess. Do not suggest fixes.
Some cases have no defect at all. If there is nothing to report, say so. Do not invent findings.

Severity: P1 = wrong result, data loss, crash or security hole in normal use.
P2 = wrong only in some conditions, or an error that is missed.
P3 = small, but still a real defect.

Answer in exactly this form, with one FOUND line for each finding:

CASE <id>
FOUND: P1 path/to/file.go:123 | one-line statement
FOUND: P2 path/to/other.go:40 | one-line statement
END CASE

If there is nothing to report, answer in this form instead:

CASE <id>
NOTHING
END CASE

Use the file path and the line numbers exactly as the case text shows them.
Each finding is one FOUND line. Write the block once. Anything outside the block is not read.

The id of this case is: %s

----- CASE TEXT -----
"""


class Usage(Exception):
    """Wrong use or unreadable input: exit code 2."""


def err(msg):
    sys.stderr.write("calibrate: %s\n" % msg)


def out(text):
    sys.stdout.write(text)


def tidy(s, limit=200):
    """One printable line: control characters become spaces, long text is cut."""
    s = str(s)[:limit + 1]
    chars = []
    for ch in s:
        o = ord(ch)
        chars.append(" " if o < 32 or 127 <= o < 160 else ch)
    s = "".join(chars)
    return s if len(s) <= limit else s[:limit] + "..."


def is_int(v):
    return type(v) is int


def read_text(path, what):
    """A UTF-8 file (a BOM is dropped) as text with LF line ends; refuses more than 4 MB."""
    try:
        with open(path, "rb") as f:
            data = f.read(MAX_FILE + 1)
    except OSError as e:
        raise Usage("cannot read %s %s: %s" % (what, tidy(path, 120), e.strerror or type(e).__name__))
    if len(data) > MAX_FILE:
        raise Usage("%s %s is over 4 MB" % (what, tidy(path, 120)))
    try:
        text = data.decode("utf-8-sig")
    except UnicodeDecodeError:
        raise Usage("%s %s is not UTF-8 text" % (what, tidy(path, 120)))
    return text.replace("\r\n", "\n").replace("\r", "\n")


def write_text(path, text):
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def path_parts(p):
    """A path as components: Windows separators allowed, empty and . components dropped."""
    return [c for c in p.replace("\\", "/").split("/") if c not in ("", ".")]


def path_match(a, b):
    """Whole components from the right, at least the file name; the shorter path must agree with the longer."""
    if not a or not b:
        return False
    k = min(len(a), len(b))
    return a[-k:] == b[-k:]


def normalise(s):
    return " ".join(s.split()).lower()


def inside(child, parent):
    """True when child is parent or lies below it (resolved paths, whole components)."""
    c = os.path.normcase(os.path.realpath(child))
    p = os.path.normcase(os.path.realpath(parent))
    try:
        return os.path.commonpath([c, p]) == p
    except ValueError:
        return False


# ---------------------------------------------------------------- pack and key

class Pack(object):
    def __init__(self, texts, strays):
        self.texts = texts
        self.strays = strays
        self.sha = hash_cases(texts)


def hash_cases(texts):
    h = hashlib.sha256()
    for cid in sorted(texts):
        data = texts[cid].encode("utf-8")
        h.update(("%s %d\n" % (cid, len(data))).encode("utf-8"))
        h.update(data)
    return h.hexdigest()


def load_pack(pack_dir):
    if not os.path.isdir(pack_dir):
        raise Usage("pack folder not found: %s" % tidy(pack_dir, 120))
    cases_dir = os.path.join(pack_dir, "cases")
    if not os.path.isdir(cases_dir):
        raise Usage("the pack has no cases folder: %s" % tidy(cases_dir, 120))
    try:
        names = sorted(n for n in os.listdir(cases_dir) if not n.startswith("."))
    except OSError as e:
        raise Usage("cannot list %s: %s" % (tidy(cases_dir, 120), e.strerror or type(e).__name__))
    if len(names) > MAX_CASES:
        raise Usage("the pack has more than %d cases" % MAX_CASES)
    texts, strays = {}, []
    for name in names:
        path = os.path.join(cases_dir, name)
        if name.endswith(".md") and os.path.isfile(path):
            texts[name[:-3]] = read_text(path, "case file")
        else:
            strays.append(name)
    return Pack(texts, strays)


def _no_dupes(pairs):
    d = {}
    for k, v in pairs:
        if k in d:
            raise ValueError("duplicate field '%s'" % tidy(k, 40))
        d[k] = v
    return d


def parse_defect(where, n, d, seen, cid):
    at = "%s: defect #%d" % (where, n)
    if not isinstance(d, dict):
        raise Usage(at + " must be an object")
    for name in d:
        if name not in DEFECT_FIELDS:
            raise Usage("%s: unknown field '%s'" % (at, tidy(name, 40)))
    for name in ("id", "file", "line", "severity", "note"):
        if name not in d:
            raise Usage("%s: missing field %s" % (at, name))
    did = d["id"]
    if not isinstance(did, str) or not ID_RE.match(did):
        raise Usage(at + ": id must be 1 to 40 characters of a-z, 0-9 and -")
    at = "%s (%s)" % (at, did)
    if did in seen:
        raise Usage("%s: duplicate defect id, already used in case '%s'" % (at, tidy(seen[did], 60)))
    seen[did] = cid
    f = d["file"]
    if not isinstance(f, str) or not path_parts(f):
        raise Usage(at + ": file must be a non-empty path")
    line = d["line"]
    if not is_int(line) or line < 1:
        raise Usage(at + ": line must be a whole number, 1 or more")
    end = d.get("line_end", line)
    if not is_int(end) or end < line:
        raise Usage(at + ": line_end must be a whole number, not below line")
    sev = d["severity"]
    if not isinstance(sev, str) or sev not in SEVERITIES:
        raise Usage(at + ": severity must be P1, P2 or P3")
    pts = d.get("points", DEFAULT_POINTS[sev])
    if not is_int(pts) or pts < 1:
        raise Usage(at + ": points must be a whole number, 1 or more")
    note = d["note"]
    if not isinstance(note, str) or not note.strip():
        raise Usage(at + ": note must be non-empty text")
    return {"id": did, "file": f, "parts": path_parts(f), "line": line, "line_end": end, "severity": sev,
            "points": pts, "note": note}


def parse_key(raw):
    """key.json content -> {case id: [defect, ...]} in key order; Usage with one line when it is wrong."""
    if not isinstance(raw, dict):
        raise Usage("key: the top level must be an object")
    for name in raw:
        if name not in ("version", "cases"):
            raise Usage("key: unknown field '%s'" % tidy(name, 40))
    if "version" not in raw:
        raise Usage("key: no version field")
    v = raw["version"]
    if not is_int(v) or v != 1:
        raise Usage("key: unknown version %s (this tool reads version 1)" % tidy(json.dumps(v), 20))
    cases = raw.get("cases")
    if not isinstance(cases, dict):
        raise Usage("key: cases must be an object")
    result, seen = {}, {}
    for cid, entry in cases.items():
        where = "key: case '%s'" % tidy(cid, 60)
        if not isinstance(entry, dict):
            raise Usage(where + ": must be an object with a defects list")
        for name in entry:
            if name != "defects":
                raise Usage("%s: unknown field '%s'" % (where, tidy(name, 40)))
        defects = entry.get("defects")
        if not isinstance(defects, list):
            raise Usage(where + ": defects must be a list")
        result[cid] = [parse_defect(where, n, d, seen, cid) for n, d in enumerate(defects, 1)]
    return result


def load_key(path):
    """(cases, sha256 of the canonical key). The hash does not change with spacing or line ends."""
    text = read_text(path, "key file")
    try:
        raw = json.loads(text, object_pairs_hook=_no_dupes)
    except (ValueError, RecursionError) as e:
        raise Usage("key: not valid JSON (%s)" % tidy(e, 80))
    cases = parse_key(raw)
    canon = json.dumps(raw, sort_keys=True, separators=(",", ":"))
    return cases, hashlib.sha256(canon.encode("utf-8")).hexdigest()


def check_all(pack_dir, key_path):
    """(pack, key cases, key hash, problems). problems is a list of one-line texts; empty means the pack is fit."""
    pack = load_pack(pack_dir)
    kcases, key_sha = load_key(key_path)
    problems = []
    if inside(key_path, pack_dir):
        problems.append("the key file is inside the pack folder; keys must be outside anything a reviewer can read")
    for name in pack.strays:
        problems.append("the cases folder holds %s, which is not a .md case file" % tidy(name, 60))
    for cid in sorted(pack.texts):
        if not ID_RE.match(cid):
            problems.append("case id '%s' is not [a-z0-9-]{1,40}" % tidy(cid, 60))
        if cid not in kcases:
            problems.append("case '%s' has no entry in the key" % tidy(cid, 60))
    for cid in sorted(kcases):
        if cid not in pack.texts:
            problems.append("the key has case '%s' but the pack has no such case file" % tidy(cid, 60))
    norm = dict((cid, normalise(t)) for cid, t in pack.texts.items())
    for cid in sorted(kcases):
        for d in kcases[cid]:
            idre = re.compile(r"(?<![a-z0-9_-])" + re.escape(d["id"]) + r"(?![a-z0-9_-])")
            note = normalise(d["note"])
            for pid in sorted(pack.texts):
                if idre.search(norm[pid]):
                    problems.append("case '%s' contains the id of defect %s (case '%s')" % (pid, d["id"], cid))
                if len(note) >= 12 and note in norm[pid]:
                    problems.append("case '%s' contains the note of defect %s (case '%s')" % (pid, d["id"], cid))
    if not [c for c in pack.texts if c in kcases and not kcases[c]]:
        problems.append("the pack has no clean control (a case whose key lists no defects)")
    return pack, kcases, key_sha, problems


# ---------------------------------------------------------------- reply parsing

def tidy_line(raw):
    """A reply line without Markdown bold, backticks, quote marks, bullets and a list number."""
    s = raw[:LINE_CAP].replace("*", "").replace("`", "").strip()
    s = s.lstrip(">#+- \t")
    n = 0
    while n < len(s) and n < 4 and s[n] in "0123456789":
        n += 1
    if 0 < n < 4 and n < len(s) and s[n] in ".)":
        s = s[n + 1:].lstrip(">#+- \t")
    return s


def parse_lines(tail):
    """'12' or '12-20' -> (12, 12) or (12, 20); None when it is neither."""
    tail = tail.strip().replace(EN_DASH, "-")
    first, sep, second = tail.partition("-")
    nums = []
    for part in ((first, second) if sep else (first,)):
        part = part.strip()
        if not (part.isascii() and part.isdigit()) or len(part) > 9:
            return None
        nums.append(int(part))
    if nums[0] < 1 or nums[-1] < 1:
        return None
    a, b = nums[0], nums[-1]
    return (a, b) if a <= b else (b, a)


def parse_location(loc):
    """'path:12', 'path:12-20' or 'path:12:5' -> (path, first line, last line); None when it cannot be read."""
    loc = loc.strip().strip("<>()[]\"'").strip()
    path, sep, tail = loc.rpartition(":")
    if not sep or not path.strip():
        return None
    nums = parse_lines(tail)
    if nums is None:
        return None
    p2, sep2, t2 = path.rpartition(":")
    if sep2 and p2.strip() and tail.strip().isascii() and tail.strip().isdigit() and t2.isascii() and t2.isdigit() \
            and 0 < len(t2) <= 9 and int(t2) >= 1:
        path, nums = p2, (int(t2), int(t2))  # path:line:column
    parts = path_parts(path.strip())
    if not parts:
        return None
    return "/".join(parts), nums[0], nums[1]


def parse_found(s):
    """A cleaned line -> a finding dict, BAD when it starts with FOUND but cannot be read, None for other text."""
    if s[:5].lower() != "found":
        return None
    rest = s[5:].lstrip()
    if not rest.startswith(":"):
        return None
    head, _, stmt = rest[1:].strip().partition("|")
    parts = head.split(None, 1)
    if len(parts) != 2:
        return BAD
    sev = parts[0].strip("[]()").upper()
    if sev not in SEVERITIES:
        return BAD
    loc = parse_location(parts[1])
    if loc is None:
        return BAD
    path, a, b = loc
    return {"sev": sev, "path": path, "parts": path.split("/"), "a": a, "b": b, "statement": tidy(stmt.strip(), 300)}


def _finish(cur, closed):
    cid = cur["id"]
    if not closed:
        return (cid, "bad", [], "no END CASE line")
    if cur["bad"]:
        return (cid, "bad", [], cur["bad"])
    if cur["nothing"] and cur["found"]:
        return (cid, "bad", [], "both NOTHING and FOUND lines")
    if cur["nothing"]:
        return (cid, "nothing", [], "")
    if cur["found"]:
        return (cid, "found", cur["found"], "")
    return (cid, "bad", [], "the block is empty")


def parse_reply(text):
    """Reply text -> [(case id, status, findings, reason)], status 'found', 'nothing' or 'bad', in reply order.
    Text outside CASE ... END CASE blocks is ignored."""
    blocks, cur = [], None
    for raw in text.split("\n"):
        line = tidy_line(raw)
        if not line:
            continue
        head = line.rstrip(" :.")
        m = CASE_RE.match(head)
        if m:
            if cur is not None:
                blocks.append(_finish(cur, False))
            cur = {"id": m.group(1).lower(), "found": [], "nothing": False, "bad": ""}
            continue
        if cur is None:
            continue
        if END_RE.match(head):
            blocks.append(_finish(cur, True))
            cur = None
        elif line.rstrip(" :.!").lower() == "nothing":
            cur["nothing"] = True
        else:
            f = parse_found(line)
            if f is BAD:
                cur["bad"] = cur["bad"] or "a FOUND line cannot be read"
            elif f is not None:
                cur["found"].append(f)
    if cur is not None:
        blocks.append(_finish(cur, False))
    return blocks


# ---------------------------------------------------------------- scoring

def canonical(findings):
    """Findings without exact repeats, in an order that does not depend on the reply."""
    seen = {}
    for f in findings:
        seen.setdefault(("/".join(f["parts"]), f["a"], f["b"], f["sev"]), f)
    return [seen[k] for k in sorted(seen)]


def assign(defects, findings, slack):
    """{defect index: finding index}: closest first, ties by key order; one finding per defect and the reverse."""
    pairs = []
    for fi, f in enumerate(findings):
        for di, d in enumerate(defects):
            if not path_match(f["parts"], d["parts"]):
                continue
            gap = max(0, d["line"] - f["b"], f["a"] - d["line_end"])
            if gap <= slack:
                pairs.append((gap, di, fi))
    pairs.sort()
    chosen, used = {}, set()
    for gap, di, fi in pairs:
        if di in chosen or fi in used:
            continue
        chosen[di] = fi
        used.add(fi)
    return chosen


def severity_call(defect_sev, called):
    if called == defect_sev:
        return "right"
    return "too_low" if RANK[called] > RANK[defect_sev] else "too_high"


def entry_of(f, verdict=None):
    e = {"file": f["path"], "line": f["a"], "line_end": f["b"], "severity": f["sev"]}
    if verdict is not None:
        e["verdict"] = verdict
    return e


def score_case(defects, block, slack, grades, used_grades):
    """One case -> (record, listing). listing holds (kind, finding, verdict) for the person who grades."""
    rec = {"status": "not_answered", "hits": [], "missed": [d["id"] for d in defects], "unkeyed": [],
           "control_findings": []}
    listing = []
    if block is None or block[0] == "bad":
        return rec, listing
    status, findings = block[0], canonical(block[1])
    if status == "nothing":
        rec["status"] = "nothing"
        return rec, listing
    rec["status"] = "answered"
    if not defects:
        for f in findings:
            rec["control_findings"].append(entry_of(f))
            listing.append(("FALSE ALARM", f, ""))
        return rec, listing
    chosen = assign(defects, findings, slack)
    taken = set(chosen.values())
    rec["hits"] = []
    rec["missed"] = []
    for di, d in enumerate(defects):
        if di in chosen:
            called = findings[chosen[di]]["sev"]
            rec["hits"].append({"defect": d["id"], "severity": d["severity"], "called": called,
                                "call": severity_call(d["severity"], called), "points": d["points"]})
        else:
            rec["missed"].append(d["id"])
    for fi, f in enumerate(findings):
        if fi in taken:
            continue
        verdict = "ungraded"
        for g in grades:
            if path_match(g["parts"], f["parts"]) and f["a"] <= g["line"] <= f["b"]:
                verdict = g["verdict"]
                used_grades.add(id(g))
                break
        rec["unkeyed"].append(entry_of(f, verdict))
        listing.append(("UNKEYED", f, verdict))
    return rec, listing


def totals_of(kcases, records):
    t = dict((k, 0) for k in TOTAL_KEYS)
    t["by_severity"] = dict((s, {"hit": 0, "total": 0}) for s in SEVERITIES)
    t["false_alarms_on_controls"] = 0
    for cid, defects in kcases.items():
        rec = records[cid]
        t["defects"] += len(defects)
        for d in defects:
            t["max_points"] += d["points"]
            t["by_severity"][d["severity"]]["total"] += 1
        for h in rec["hits"]:
            t["hit"] += 1
            t["points"] += h["points"]
            t["by_severity"][h["severity"]]["hit"] += 1
            t["severity_" + h["call"]] += 1
        for u in rec["unkeyed"]:
            if u["verdict"] == "real":
                t["extras"] += 1
            elif u["verdict"] == "false_alarm":
                t["false_alarms"] += 1
            else:
                t["ungraded"] += 1
        t["false_alarms_on_controls"] += len(rec["control_findings"])
        t["false_alarms"] += len(rec["control_findings"])
        if rec["status"] == "not_answered":
            t["not_answered"] += 1
    return t


def load_grades(path):
    text = read_text(path, "grades file")
    try:
        raw = json.loads(text)
    except (ValueError, RecursionError) as e:
        raise Usage("grades: not valid JSON (%s)" % tidy(e, 80))
    if not isinstance(raw, list):
        raise Usage("grades: the top level must be a list")
    grades = []
    for n, g in enumerate(raw, 1):
        at = "grades: entry #%d" % n
        if not isinstance(g, dict):
            raise Usage(at + " must be an object")
        for name in g:
            if name not in ("case", "file", "line", "verdict"):
                raise Usage("%s: unknown field '%s'" % (at, tidy(name, 40)))
        if not isinstance(g.get("case"), str):
            raise Usage(at + ": case must be text")
        if not isinstance(g.get("file"), str) or not path_parts(g["file"]):
            raise Usage(at + ": file must be a non-empty path")
        if not is_int(g.get("line")) or g["line"] < 1:
            raise Usage(at + ": line must be a whole number, 1 or more")
        if not isinstance(g.get("verdict"), str) or g["verdict"] not in VERDICTS:
            raise Usage(at + ": verdict must be real or false_alarm")
        grades.append({"case": g["case"], "file": g["file"], "parts": path_parts(g["file"]), "line": g["line"],
                       "verdict": g["verdict"]})
    return grades


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc)


def slug_of(name):
    s = SLUG_RE.sub("-", name.lower()).strip("-")[:40].strip("-")
    return s or "reviewer"


def publish(tmp, out_dir, base):
    """Give the finished temporary file its final name without ever replacing a file: base.json, base-2.json..."""
    n = 1
    while True:
        name = base + ".json" if n == 1 else "%s-%d.json" % (base, n)
        final = os.path.join(out_dir, name)
        try:
            os.link(tmp, final)
        except FileExistsError:
            n += 1
            continue
        except (OSError, AttributeError, NotImplementedError):
            if os.path.exists(final):
                n += 1
                continue
            try:
                os.rename(tmp, final)  # refuses to replace a file on Windows
            except FileExistsError:
                n += 1
                continue
        return name


def save_run(out_dir, base, record):
    try:
        os.makedirs(out_dir, exist_ok=True)
    except OSError as e:
        raise Usage("cannot create %s: %s" % (tidy(out_dir, 120), e.strerror or type(e).__name__))
    data = json.dumps(record, indent=1, sort_keys=True) + "\n"
    fd, tmp = tempfile.mkstemp(dir=out_dir, prefix=".run-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(data)
        return publish(tmp, out_dir, base)
    finally:
        try:
            if os.path.exists(tmp):
                os.unlink(tmp)
        except OSError:
            pass


def fmt_num(v):
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        return "%g" % v
    return "-"


def cmd_check(a):
    pack, kcases, key_sha, problems = check_all(a.pack, a.key)
    if problems:
        for p in problems:
            err("check failed: " + p)
        return 1
    n_def = sum(len(v) for v in kcases.values())
    n_ctl = len([c for c in kcases if not kcases[c]])
    out("ok: %d cases, %d defects, %d clean controls; pack sha256 %s, key sha256 %s\n"
        % (len(pack.texts), n_def, n_ctl, pack.sha[:12], key_sha[:12]))
    return 0


def cmd_brief(a):
    # No key argument, no key read: a reviewer's job must never be able to reach one through this command.
    if not ID_RE.match(a.case):
        raise Usage("the case id must be 1 to 40 characters of a-z, 0-9 and -")
    path = os.path.join(a.pack, "cases", a.case + ".md")
    if not os.path.isfile(path):
        raise Usage("no such case: %s" % a.case)
    text = read_text(path, "case file")
    out(BRIEF % a.case + text + ("" if text.endswith("\n") else "\n"))
    return 0


def cmd_score(a):
    name = tidy(a.reviewer, 80).strip()
    if not name:
        raise Usage("the reviewer name is empty")
    pack, kcases, key_sha, problems = check_all(a.pack, a.key)
    if problems:
        for p in problems:
            err("check failed: " + p)
        return 1
    grades = load_grades(a.grades) if a.grades else []
    warnings = []
    chosen = {}
    for path in a.reply:
        for cid, status, findings, reason in parse_reply(read_text(path, "reply file")):
            if cid not in pack.texts:
                warnings.append("the reply names case '%s', which is not in the pack; ignored" % tidy(cid, 40))
                continue
            if cid in chosen:
                warnings.append("case '%s' is answered more than once; the last block counts" % cid)
            chosen[cid] = (status, findings, reason)
    records, listing, used = {}, [], set()
    for cid in sorted(pack.texts):
        block = chosen.get(cid)
        if block is not None and block[0] == "bad":
            warnings.append("case '%s': the block cannot be parsed (%s); counted as not answered" % (cid, block[2]))
        grades_here = [g for g in grades if g["case"] == cid]
        records[cid], more = score_case(kcases[cid], block, a.slack, grades_here, used)
        listing += [(cid,) + m for m in more]
    for g in grades:
        if id(g) not in used:
            warnings.append("a grade for case '%s' %s:%d matches no unkeyed finding" % (
                tidy(g["case"], 40), tidy(g["file"], 80), g["line"]))
    for w in warnings:
        err("warning: " + w)
    t = totals_of(kcases, records)
    now = utc_now()
    record = {"kind": "calibration-run", "version": 1, "reviewer": name, "created": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
              "pack_sha256": pack.sha, "key_sha256": key_sha, "case_count": len(pack.texts), "slack": a.slack,
              "seconds": a.seconds, "cost": a.cost, "totals": t, "cases": records}
    saved = save_run(a.out, "%s-%s" % (slug_of(name), now.strftime("%Y%m%dT%H%M%SZ")), record)
    if listing:
        out("Findings for a person to grade (add the unkeyed ones to a --grades file):\n")
        for cid, kind, f, verdict in listing:
            out("%s %s %s:%d%s %s [%s] | %s\n" % (kind, cid, f["path"], f["a"], "-%d" % f["b"] if f["b"] != f["a"] else "",
                                                 f["sev"], verdict or "false alarm", f["statement"]))
        out("\n")
    bs = t["by_severity"]
    out("reviewer: %s\n" % name)
    out("points: %d of %d; defects hit %d of %d (P1 %d/%d, P2 %d/%d, P3 %d/%d)\n" % (
        t["points"], t["max_points"], t["hit"], t["defects"], bs["P1"]["hit"], bs["P1"]["total"], bs["P2"]["hit"],
        bs["P2"]["total"], bs["P3"]["hit"], bs["P3"]["total"]))
    out("severity calls: %d right, %d too low, %d too high\n" % (t["severity_right"], t["severity_too_low"],
                                                                t["severity_too_high"]))
    out("false alarms: %d; extras: %d; ungraded: %d; not answered: %d\n" % (
        t["false_alarms"], t["extras"], t["ungraded"], t["not_answered"]))
    if a.seconds is not None or a.cost is not None:
        out("seconds: %s; cost: %s\n" % (fmt_num(a.seconds), fmt_num(a.cost)))
    out("saved: %s\n" % os.path.join(a.out, saved))
    return 0


# ---------------------------------------------------------------- the table

def esc(s):
    """Table cell text: no newline, backslash and pipe escaped."""
    return tidy(s, 120).replace("\\", "\\\\").replace("|", "\\|")


def run_view(stem, r):
    """What the table needs from one run file; ValueError when the file is not a usable version 1 run."""
    try:
        if r["kind"] != "calibration-run" or r["version"] != 1:
            raise ValueError("not a version 1 calibration run")
        t = r["totals"]
        view = {"stem": stem, "name": tidy(r["reviewer"], 80), "pack": r["pack_sha256"], "key": r["key_sha256"],
                "t": dict((k, int(t[k])) for k in TOTAL_KEYS), "hits": {}, "missed": [],
                "sev": dict((s, (int(t["by_severity"][s]["hit"]), int(t["by_severity"][s]["total"])))
                            for s in SEVERITIES),
                "seconds": r.get("seconds"), "cost": r.get("cost")}
        for rec in r["cases"].values():
            for h in rec["hits"]:
                view["hits"][str(h["defect"])] = int(h["points"])
            view["missed"].extend(str(m) for m in rec["missed"])
    except (KeyError, TypeError, ValueError, AttributeError):
        raise ValueError("not a usable run file")
    if not isinstance(view["pack"], str) or not isinstance(view["key"], str):
        raise ValueError("not a usable run file")
    return view


def load_runs(out_dir):
    if not os.path.isdir(out_dir):
        raise Usage("results folder not found: %s" % tidy(out_dir, 120))
    runs = []
    for name in sorted(os.listdir(out_dir)):
        if name.startswith(".") or not name.endswith(".json"):
            continue
        path = os.path.join(out_dir, name)
        try:
            runs.append(run_view(name[:-5], json.loads(read_text(path, "run file"))))
        except (Usage, ValueError, RecursionError):
            err("warning: %s is not a usable run file; skipped" % tidy(name, 80))
    return runs


def group_lines(pack_sha, key_sha, runs):
    runs = sorted(runs, key=lambda r: (-r["t"]["points"], r["t"]["false_alarms"], r["name"].lower(), r["stem"]))
    first = runs[0]["t"]
    lines = ["## Pack %s, key %s" % (esc(pack_sha[:12]), esc(key_sha[:12])), "",
             "Pack SHA-256: %s. Key SHA-256: %s." % (esc(pack_sha), esc(key_sha)),
             "%d runs on %d defects (%d points at most). These scores fit this pack only. "
             "A difference of one or two defects is noise." % (len(runs), first["defects"], first["max_points"]), "",
             "| Reviewer | Run | Points | Max | Defects hit | P1 | P2 | P3 | Severity right | Too low | Too high "
             "| False alarms | Extras | Ungraded | Not answered | Seconds | Cost |",
             "|" + "---|" * 17]
    for r in runs:
        t = r["t"]
        cells = [esc(r["name"]), esc(r["stem"]), t["points"], t["max_points"], "%d/%d" % (t["hit"], t["defects"])]
        cells += ["%d/%d" % r["sev"][s] for s in SEVERITIES]
        cells += [t["severity_right"], t["severity_too_low"], t["severity_too_high"], t["false_alarms"], t["extras"],
                  t["ungraded"], t["not_answered"], fmt_num(r["seconds"]), fmt_num(r["cost"])]
        lines.append("| " + " | ".join(str(c) for c in cells) + " |")
    lines += ["", "### Defects hit", "", "| Reviewer | Run | Hit | Missed |", "|---|---|---|---|"]
    for r in runs:
        hit = ", ".join(esc(d) for d in sorted(r["hits"])) or "-"
        missed = ", ".join(esc(d) for d in sorted(r["missed"])) or "-"
        lines.append("| %s | %s | %s | %s |" % (esc(r["name"]), esc(r["stem"]), hit, missed))
    counts = {}
    for r in runs:
        counts[r["name"]] = counts.get(r["name"], 0) + 1
    labels = [r["name"] if counts[r["name"]] == 1 else "%s [%s]" % (r["name"], r["stem"]) for r in runs]
    pairs = []
    for i, j in itertools.combinations(range(len(runs)), 2):
        x, y = runs[i], runs[j]
        if x["name"] == y["name"]:
            continue
        both = set(x["hits"]) | set(y["hits"])
        points = sum(x["hits"].get(d, y["hits"].get(d, 0)) for d in both)
        la, lb = sorted([labels[i], labels[j]])
        pairs.append((-len(both), -points, la, lb))
    lines += ["", "### Pairs: defects found together", ""]
    if not pairs:
        lines.append("Fewer than two reviewers, so no pairs.")
    else:
        lines += ["Out of %d defects and %d points." % (first["defects"], first["max_points"]), "",
                  "| Reviewer A | Reviewer B | Defects together | Points together |", "|---|---|---|---|"]
        for n_def, n_pts, la, lb in sorted(pairs):
            lines.append("| %s | %s | %d | %d |" % (esc(la), esc(lb), -n_def, -n_pts))
    return lines


def cmd_table(a):
    runs = load_runs(a.out)
    if a.pack:
        sha = load_pack(a.pack).sha
        runs = [r for r in runs if r["pack"] == sha]
    if not runs:
        out("No runs found.\n")
        return 0
    groups = {}
    for r in runs:
        groups.setdefault((r["pack"], r["key"]), []).append(r)
    lines = []
    for (pack_sha, key_sha) in sorted(groups):
        if lines:
            lines.append("")
        lines += group_lines(pack_sha, key_sha, groups[(pack_sha, key_sha)])
    out("\n".join(lines) + "\n")
    return 0


# ---------------------------------------------------------------- command line

class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Usage("%s: %s" % (self.prog, message))


def _nonneg_int(s):
    try:
        v = int(s)
    except ValueError:
        raise argparse.ArgumentTypeError("%s is not a whole number" % tidy(s, 40))
    if v < 0:
        raise argparse.ArgumentTypeError("%s is below zero" % tidy(s, 40))
    return v


def _nonneg_float(s):
    try:
        v = float(s)
    except ValueError:
        raise argparse.ArgumentTypeError("%s is not a number" % tidy(s, 40))
    if not math.isfinite(v) or v < 0:
        raise argparse.ArgumentTypeError("%s is not a number of zero or more" % tidy(s, 40))
    return v


def build_parser():
    p = Parser(prog="calibrate.py", description="Seeded-defect calibration kit for reviewers.", allow_abbrev=False)
    sub = p.add_subparsers(dest="command", metavar="command")
    sub.required = True
    c = sub.add_parser("check", help="check a pack against its key", allow_abbrev=False)
    c.add_argument("--pack", required=True)
    c.add_argument("--key", required=True)
    c.set_defaults(func=cmd_check)
    b = sub.add_parser("brief", help="print the blind brief for one case", allow_abbrev=False)
    b.add_argument("--pack", required=True)
    b.add_argument("--case", required=True)
    b.set_defaults(func=cmd_brief)
    s = sub.add_parser("score", help="score replies and keep the run", allow_abbrev=False)
    s.add_argument("--pack", required=True)
    s.add_argument("--key", required=True)
    s.add_argument("--reply", action="append", required=True)
    s.add_argument("--reviewer", required=True)
    s.add_argument("--seconds", type=_nonneg_float)
    s.add_argument("--cost", type=_nonneg_float)
    s.add_argument("--slack", type=_nonneg_int, default=5)
    s.add_argument("--grades")
    s.add_argument("--out", required=True)
    s.set_defaults(func=cmd_score)
    t = sub.add_parser("table", help="print the tables for the kept runs", allow_abbrev=False)
    t.add_argument("--out", required=True)
    t.add_argument("--pack")
    t.set_defaults(func=cmd_table)
    return p


def main(argv=None):
    try:
        args = build_parser().parse_args(argv)
        return args.func(args)
    except Usage as e:
        err(tidy(e, 400))
        return 2
    except OSError as e:
        err(tidy("%s: %s" % (type(e).__name__, e.strerror or e), 300))
        return 2
    except Exception as e:  # never a traceback for the user
        err(tidy("internal error: %s: %s" % (type(e).__name__, e), 300))
        return 2


if __name__ == "__main__":
    for _s in (sys.stdout, sys.stderr):
        try:
            _s.reconfigure(encoding="utf-8", errors="replace", newline="\n")
        except (AttributeError, ValueError, OSError):
            pass
    sys.exit(main())
