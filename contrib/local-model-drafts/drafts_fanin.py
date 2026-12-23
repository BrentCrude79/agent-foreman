r"""Fan-in for a fan-out group: one report over all the jobs of a group. No model involved.

Usage (always with python -I):
  python -I drafts_fanin.py --home DIR --group ID [--queue DIR] [--runs DIR]

Reads <home>/groups/<ID>.json (written by drafts_enqueue.py --targets) and the queue and run folders (default
<home>/queue and <home>/runs/fq), and writes <home>/groups/<ID>.report.md through a temporary file and a replace: a table
(target, job, state: found / nothing / held / waiting), then each job's result block in target order; a block longer than
20000 characters is cut with a note. A job that has a report-only continuation (<job>-rpt) is represented by that
continuation. It is safe to run at any time and repeatedly (the runner calls it after every job of a group that finishes or
is held), and it changes nothing but the report file.
Exit 0 = every job has finished or is held, 3 = some job is still waiting, 1 = bad input (the report is not written).
Result text is data: it is never executed, never used as a path, and fenced in the report. Python 3.9 or later.
"""
import argparse
import json
import os
import re
import sys

ID_RE = re.compile(r"^[a-z0-9-]+$")
JOB_NAME_RE = re.compile(r"^[123]-[01]-[0-9]{14}-([a-z0-9-]+)\.job$")
FOLDERS = ("pending", "running", "done", "held")
MAX_BLOCK = 20000   # characters of one job's result block
MAX_READ = 4 << 20  # bytes read from any one file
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
            m = JOB_NAME_RE.match(n)
            if m and m.group(1) not in idx:
                idx[m.group(1)] = d
    return idx


def describe(jid, idx, runs):
    """(state, via, text) of one job. state is found, nothing, held or waiting; via is the report-only continuation that
    stands for the job ("" when there is none); text is the result block (never used as a path or run)."""
    eff, via = jid, ""
    if jid + "-rpt" in idx:
        eff = via = jid + "-rpt"
    where = idx.get(eff, "")
    if where in ("", "pending", "running"):
        return "waiting", via, "Waiting: the job is %s." % (where or "not in the queue")
    run = os.path.join(runs, eff)
    if where == "held":
        reason = read_text(os.path.join(run, "reason.txt"))
        return "held", via, "Held: " + ((reason or "").strip() or "(no reason recorded)")
    body = read_text(os.path.join(run, "report.md"))
    if body is None:
        body = read_text(os.path.join(run, eff + ".log"))
    msg = final_message(body) if body else ""
    if not msg.strip():
        return "nothing", via, "(the job left no result text)"
    return ("nothing" if verdict_of(msg) == "NOTHING" else "found"), via, msg


def load_group(path, gid):
    try:
        with open(path, "rb") as f:
            raw = f.read(MAX_READ + 1)
        data = json.loads(raw[:MAX_READ].decode("utf-8"))
    except (OSError, ValueError) as e:
        raise BadInput("cannot read the group file: %s" % (getattr(e, "strerror", None) or type(e).__name__))
    if not isinstance(data, dict) or data.get("version") != 1 or data.get("id") != gid:
        raise BadInput("the group file is not a version 1 group file for %s" % gid)
    targets = data.get("targets")
    if not isinstance(targets, list) or not targets:
        raise BadInput("the group file has no targets")
    for t in targets:
        if not isinstance(t, dict) or not all(isinstance(t.get(k), str) for k in ("package", "target", "job")):
            raise BadInput("a target in the group file is malformed")
        if not ID_RE.match(t["job"]) or len(t["job"]) > 60:
            raise BadInput("a job id in the group file is not a plain id")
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
    counts = {"found": 0, "nothing": 0, "held": 0, "waiting": 0}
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
    out = ["# Fan-in report for group %s" % clean(group["id"], 60), "",
           "Kind: %s. Base: %s. Fan-out: %s. Targets: %d (found %d, nothing %d, held %d, waiting %d). Complete: %s." % (
               clean(group.get("kind", "?"), 20), clean(group.get("base", "?"), 40), clean(group.get("fanout", "?"), 10),
               len(group["targets"]), counts["found"], counts["nothing"], counts["held"], counts["waiting"],
               "yes" if complete else "no (%d of %d jobs still waiting)" % (waiting_jobs, len(info))),
           "", "| # | target | job | state |", "|---|---|---|---|"] + rows + ["", "## Results", ""]
    out.append("\n\n".join(blocks))
    return "\n".join(out) + "\n", counts["waiting"]


def write_atomic(path, text):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    try:
        with open(tmp, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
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
        if not ID_RE.match(a.group) or len(a.group) > 60:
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
