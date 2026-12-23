r"""Fan-in for a fan-out group: one report over all the jobs of a group. No model involved.

Usage (always with python -I):
  python -I drafts_fanin.py --home DIR --group ID [--queue DIR] [--runs DIR]

Reads <home>/groups/<ID>.json (written by drafts_enqueue.py --targets) and the queue and run folders (default
<home>/queue and <home>/runs/fq), and writes <home>/groups/<ID>.report.md through a temporary file and a replace: a table
(target, job, state: found / nothing / held / no verdict / waiting), then each job's result block in target order; a block
longer than 20000 characters is cut with a note. "no verdict" is a finished job whose result has no FOUND: or NOTHING: line,
or that left no report at all; it is listed and the summary says so. A job that has a report-only continuation (<job>-rpt)
is represented by that continuation, but only when the job's own run folder holds a report-cut.txt that names it (any other
-rpt job is an ordinary job). It is safe to run at any time and repeatedly (the runner calls it after every job of a group
that finishes or is held), and it changes nothing but the report file.
Exit 0 = every job has finished or is held, 3 = some job is still waiting, 1 = bad input (the report is not written).
The group file must hold what the enqueuer writes: at most 50 targets, job ids <group>-tNN, no duplicate target, short
fields, and no more than 4 MiB.
Result text is data: it is never executed, never used as a path, and fenced in the report. Python 3.9 or later.
"""
import argparse
import json
import os
import re
import sys

ID_RE = re.compile(r"[a-z0-9-]+")
JOB_NAME_RE = re.compile(r"[123]-[01]-[0-9]{14}-([a-z0-9-]+)\.job")
PKG_RE = re.compile(r"[A-Za-z0-9._/-]+")
FOLDERS = ("pending", "running", "done", "held")
MAX_BLOCK = 20000   # characters of one job's result block
MAX_READ = 4 << 20  # bytes read from any one file
MAX_TARGETS = 50    # the enqueuer's limits, enforced again when a group file is read
MAX_TARGET_CHARS = 300
MAX_PKG_CHARS = 200
MAX_ID = 60
# control characters other than tab and newline (CR included) are dropped from every text read
_DROP = {c: None for c in list(range(0, 9)) + list(range(11, 32)) + [127]}
_MARKS = re.compile(r"^(?:[ \t]+|>|#+[ \t]|[-*][ \t]|\*\*|\*|`{1,3})")
_VERDICT = re.compile(r"^(FOUND|NOTHING)(?:\*\*)?:")
_LABEL = re.compile(r"^(?:Verdict|Report|Result)(?:\*\*)?:[ \t]*(?:\*\*)?(?:`{1,3})?(FOUND|NOTHING)")


class BadInput(Exception):
    pass


def read_text(path):
    """A file's text (control characters dropped), or None when it is missing, a symlink, in a symlinked folder, or
    unreadable. At most MAX_READ bytes."""
    try:
        if os.path.islink(path) or os.path.islink(os.path.dirname(path)) or not os.path.isfile(path):
            return None
        with open(path, "rb") as f:
            raw = f.read(MAX_READ + 1)
    except OSError:
        return None
    return raw[:MAX_READ].decode("utf-8", "replace").translate(_DROP)


def final_message(text):
    """The text after the log's first line that is exactly --- (the runner's own lines come before it); the whole text
    when there is none."""
    lines = text.split("\n")
    for i, line in enumerate(lines):
        if line == "---":
            return "\n".join(lines[i + 1:]).strip("\n")
    return text.strip("\n")


def verdict_of(text):
    """FOUND or NOTHING, from the last verdict line (the rule of drafts-lib.sh's fq_hunt_verdict: after leading spaces and
    markdown marks, FOUND: or NOTHING:, or a Verdict:/Report:/Result: label followed by one of them), else ""."""
    last = ""
    for line in text.split("\n"):
        t = line
        while True:
            u = _MARKS.sub("", t, count=1)
            if u == t:
                break
            t = u
        m = _VERDICT.match(t) or _LABEL.match(t)
        if m:
            last = m.group(1)
    return last


def index_jobs(queue):
    """{job id: queue folder} for every job file; where an id appears twice the earlier folder in FOLDERS wins."""
    idx = {}
    for d in FOLDERS:
        try:
            names = sorted(os.listdir(os.path.join(queue, d)))
        except OSError:
            continue
        for n in names:
            m = JOB_NAME_RE.fullmatch(n)
            if m and m.group(1) not in idx:
                idx[m.group(1)] = d
    return idx


def names_continuation(jid, runs):
    """Does the run folder of job `jid` hold a report-cut.txt that names jid-rpt? Only then is a job called jid-rpt the
    report-only continuation of jid."""
    text = read_text(os.path.join(runs, jid, "report-cut.txt"))
    if not text:
        return False
    return ("continuation: %s-rpt" % jid) in [line.strip() for line in text.split("\n")]


def describe(jid, idx, runs):
    """(state, via, text) of one job. state is found, nothing, held, no verdict or waiting; via is the report-only
    continuation that stands for the job ("" when there is none); text is the result block (never used as a path or run)."""
    eff, via = jid, ""
    if jid + "-rpt" in idx and names_continuation(jid, runs):
        eff = via = jid + "-rpt"
    where = idx.get(eff, "")
    if where in ("", "pending", "running"):
        return "waiting", via, "Waiting: the job is %s." % (where or "not in the queue")
    run = os.path.join(runs, eff)
    if where == "held":
        reason = read_text(os.path.join(run, "reason.txt"))
        return "held", via, "Held: " + ((reason or "").strip() or "(no reason recorded)")
    msg = ""
    for name in ("report.md", eff + ".log"):  # a blank report.md falls back to the log
        body = read_text(os.path.join(run, name))
        msg = final_message(body) if body else ""
        if msg.strip():
            break
    if not msg.strip():
        return "no verdict", via, "(the job finished but left no report text)"
    verdict = verdict_of(msg)
    if not verdict:
        return "no verdict", via, msg
    return ("nothing" if verdict == "NOTHING" else "found"), via, msg


def load_group(path, gid):
    try:
        with open(path, "rb") as f:
            raw = f.read(MAX_READ + 1)
    except OSError as e:
        raise BadInput("cannot read the group file: %s" % (e.strerror or type(e).__name__))
    if len(raw) > MAX_READ:
        raise BadInput("the group file is larger than %d bytes" % MAX_READ)
    try:
        data = json.loads(raw.decode("utf-8"))
    except ValueError as e:
        raise BadInput("cannot read the group file: %s" % type(e).__name__)
    if not isinstance(data, dict) or data.get("version") != 1 or data.get("id") != gid:
        raise BadInput("the group file is not a version 1 group file for %s" % gid)
    targets = data.get("targets")
    if not isinstance(targets, list) or not targets:
        raise BadInput("the group file has no targets")
    if len(targets) > MAX_TARGETS:
        raise BadInput("the group file has more than %d targets" % MAX_TARGETS)
    job_re = re.compile(re.escape(gid) + r"-t([0-9]{2})")
    seen = set()
    for t in targets:
        if not isinstance(t, dict) or not all(isinstance(t.get(k), str) for k in ("package", "target", "job")):
            raise BadInput("a target in the group file is malformed")
        if not ID_RE.fullmatch(t["job"]) or len(t["job"]) > MAX_ID:
            raise BadInput("a job id in the group file is not a plain id")
        m = job_re.fullmatch(t["job"])
        if not m or not 1 <= int(m.group(1)) <= MAX_TARGETS:
            raise BadInput("a job id in the group file is not one of this group's jobs (%s-tNN)" % gid)
        if not PKG_RE.fullmatch(t["package"]) or len(t["package"]) > MAX_PKG_CHARS:
            raise BadInput("a package in the group file is not a plain path of at most %d characters" % MAX_PKG_CHARS)
        if not t["target"].strip() or len(t["target"]) > MAX_TARGET_CHARS:
            raise BadInput("a target in the group file is empty or longer than %d characters" % MAX_TARGET_CHARS)
        if (t["package"], t["target"]) in seen:
            raise BadInput("the group file lists the same package and target twice")
        seen.add((t["package"], t["target"]))
    return data


def clean(s, limit=300):
    """One line of data for a table cell: control characters dropped, | escaped, cut."""
    s = str(s).translate(_DROP).replace("\n", " ")
    return s[:limit].replace("|", "\\|")


def fence_for(text):
    longest = max((len(m) for m in re.findall(r"`+", text)), default=0)
    return "`" * max(3, longest + 1)


def block(text):
    cut = ""
    if len(text) > MAX_BLOCK:
        cut = "\n[cut: the result is %d characters; the first %d are shown]" % (len(text), MAX_BLOCK)
        text = text[:MAX_BLOCK]
    f = fence_for(text)
    return "%s\n%s\n%s%s" % (f, text.rstrip("\n"), f, cut)


def build(group, idx, runs):
    """(report text, number of targets still waiting)."""
    rows, blocks, shown = [], [], {}
    counts = {"found": 0, "nothing": 0, "held": 0, "waiting": 0, "no verdict": 0}
    info = {}
    for n, t in enumerate(group["targets"], 1):
        jid = t["job"]
        if jid not in info:
            info[jid] = describe(jid, idx, runs)
        state, via, _ = info[jid]
        counts[state] += 1
        rows.append("| %d | %s | %s | %s |" % (n, clean("%s: %s" % (t["package"], t["target"])),
                                              jid + (" (via %s)" % via if via else ""), state))
        shown.setdefault(jid, []).append(n)
    done_jobs = set()
    for t in group["targets"]:
        jid = t["job"]
        if jid in done_jobs:
            continue
        done_jobs.add(jid)
        state, via, text = info[jid]
        head = "### %s (target %s): %s" % (jid, ", ".join(str(n) for n in shown[jid]), state)
        if via:
            head += "\n\nResult of the report-only continuation %s." % via
        blocks.append(head + "\n\n" + block(text))
    waiting_jobs = sum(1 for j in info if info[j][0] == "waiting")
    complete = counts["waiting"] == 0
    if not complete:
        verdict_note = "no (%d of %d jobs still waiting)" % (waiting_jobs, len(info))
    elif counts["no verdict"]:
        verdict_note = "yes, but %d target(s) have no verdict (the job finished without a FOUND: or NOTHING: line, or without a report)" % counts["no verdict"]
    else:
        verdict_note = "yes"
    out = ["# Fan-in report for group %s" % clean(group["id"], 60), "",
           "Kind: %s. Base: %s. Fan-out: %s. Targets: %d (found %d, nothing %d, held %d, waiting %d, no verdict %d). Complete: %s." % (
               clean(group.get("kind", "?"), 20), clean(group.get("base", "?"), 40), clean(group.get("fanout", "?"), 10),
               len(group["targets"]), counts["found"], counts["nothing"], counts["held"], counts["waiting"],
               counts["no verdict"], verdict_note),
           "", "| # | target | job | state |", "|---|---|---|---|"] + rows + ["", "## Results", ""]
    out.append("\n\n".join(blocks))
    return "\n".join(out) + "\n", counts["waiting"]


def write_atomic(path, text):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    try:
        with open(tmp, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def main(argv):
    ap = argparse.ArgumentParser(prog="drafts_fanin.py")
    ap.add_argument("--home", required=True)
    ap.add_argument("--group", required=True)
    ap.add_argument("--queue", default=None)
    ap.add_argument("--runs", default=None)
    try:
        a = ap.parse_args(argv)
    except SystemExit:
        return 1
    try:
        if not ID_RE.fullmatch(a.group) or len(a.group) > MAX_ID:
            raise BadInput("the group id must match [a-z0-9-]+ (max 60)")
        if not os.path.isdir(a.home):
            raise BadInput("--home is not a folder")
        queue = a.queue or os.path.join(a.home, "queue")
        runs = a.runs or os.path.join(a.home, "runs", "fq")
        groups = os.path.join(a.home, "groups")
        group = load_group(os.path.join(groups, a.group + ".json"), a.group)
        text, waiting = build(group, index_jobs(queue), runs)
        report = os.path.join(groups, a.group + ".report.md")
        try:
            write_atomic(report, text)
        except OSError as e:
            raise BadInput("cannot write the report: %s" % (e.strerror or type(e).__name__))
    except BadInput as e:
        print("fan-in refused: %s" % e, file=sys.stderr)
        return 1
    print(report)
    return 3 if waiting else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
