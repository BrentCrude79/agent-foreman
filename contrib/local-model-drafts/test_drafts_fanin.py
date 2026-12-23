r"""Tests for drafts_fanin.py: the table and the result blocks, found / nothing / held / waiting, a report-only continuation
standing for its parent, a job shared by several targets, long blocks cut, result text kept as data, a rerun giving the
same file, exit codes, and bad input. Plain asserts.

  python -I test_drafts_fanin.py [--fanin PATH]

--fanin tests another copy of drafts_fanin.py. Temp folders only; nothing is run but the script under test.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
FANIN = os.path.join(HERE, "drafts_fanin.py")
if "--fanin" in sys.argv:
    FANIN = os.path.abspath(sys.argv[sys.argv.index("--fanin") + 1])

failures = []
passed = [0]
skipped = []


def check(cond, msg):
    if cond:
        passed[0] += 1
    else:
        failures.append(msg)
        print("FAIL: " + msg)


def skip(msg):
    """A case this machine cannot run (never counted as a pass)."""
    skipped.append(msg)
    print("SKIP: " + msg)


class Home:
    """A scratch home: queue/{pending,running,done,held}, runs/fq, groups."""

    def __init__(self):
        self.root = os.path.realpath(tempfile.mkdtemp())
        for d in ("pending", "running", "done", "held"):
            os.makedirs(os.path.join(self.root, "queue", d))
        os.makedirs(os.path.join(self.root, "runs", "fq"))
        os.makedirs(os.path.join(self.root, "groups"))

    def job(self, folder, jid, prio="2-1"):
        with open(os.path.join(self.root, "queue", folder, "%s-20261201120000-%s.job" % (prio, jid)), "w") as f:
            f.write("%s hunt b.md abcdef1 40 internal/a - - - -\n" % jid)

    def run_dir(self, jid):
        d = os.path.join(self.root, "runs", "fq", jid)
        os.makedirs(d, exist_ok=True)
        return d

    def log(self, jid, final, header="Outcome: ok (turns: 5)\n"):
        with open(os.path.join(self.run_dir(jid), jid + ".log"), "w", encoding="utf-8") as f:
            f.write(header + "---\n" + final)

    def report_md(self, jid, text):
        with open(os.path.join(self.run_dir(jid), "report.md"), "w", encoding="utf-8") as f:
            f.write(text)

    def cut(self, jid, rid=None):
        """The parent's report-cut.txt, which makes <jid>-rpt its report-only continuation."""
        with open(os.path.join(self.run_dir(jid), "report-cut.txt"), "w", encoding="utf-8") as f:
            f.write("continuation: %s\nbranch: none\nbase: abcdef1\nstate: intended\n" % (rid or jid + "-rpt"))

    def reason(self, jid, text):
        with open(os.path.join(self.run_dir(jid), "reason.txt"), "w", encoding="utf-8") as f:
            f.write(text)

    def group(self, gid, targets, **extra):
        data = {"version": 1, "id": gid, "kind": "hunt", "base": "abcdef1", "fanout": "on", "targets": targets}
        data.update(extra)
        with open(os.path.join(self.root, "groups", gid + ".json"), "w", encoding="utf-8") as f:
            json.dump(data, f)

    def report(self, gid):
        p = os.path.join(self.root, "groups", gid + ".report.md")
        if not os.path.exists(p):
            return None
        with open(p, encoding="utf-8") as f:
            return f.read()

    def fanin(self, gid, *extra):
        r = subprocess.run([sys.executable, "-I", FANIN, "--home", self.root, "--group", gid] + list(extra),
                           capture_output=True, text=True, encoding="utf-8")
        return r.returncode, r.stdout, r.stderr

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


def tg(n, pkg, text, job):
    return {"line": n, "package": pkg, "target": text, "job": job}


def main():
    # 1: found, nothing and held, all finished: exit 0, the table, the blocks in target order
    h = Home()
    h.group("g1", [tg(1, "internal/a", "the parser", "g1-t01"), tg(2, "cmd/tool", "the flags", "g1-t02"),
                   tg(3, "internal/b", "retries", "g1-t03")])
    h.job("done", "g1-t01"); h.log("g1-t01", "FOUND: off by one in Parse\nevidence: a.go line 4\n")
    h.job("done", "g1-t02"); h.log("g1-t02", "NOTHING: the flags are fine\n")
    h.job("held", "g1-t03"); h.reason("g1-t03", "empty result (rc=0)\n")
    rc, out, err = h.fanin("g1")
    rep = h.report("g1")
    check(rc == 0, "1 complete group: exit %d (%s)" % (rc, err))
    check(out.strip() == os.path.join(h.root, "groups", "g1.report.md"), "1 stdout is the report path: %r" % out)
    check(rep is not None and "| 1 | internal/a: the parser | g1-t01 | found |" in rep, "1 row 1: %r" % rep)
    check(rep is not None and "| 2 | cmd/tool: the flags | g1-t02 | nothing |" in rep, "1 row 2")
    check(rep is not None and "| 3 | internal/b: retries | g1-t03 | held |" in rep, "1 row 3")
    check(rep is not None and "Complete: yes" in rep and "found 1, nothing 1, held 1, waiting 0" in rep, "1 summary line")
    if rep:
        i1, i2, i3 = rep.find("### g1-t01"), rep.find("### g1-t02"), rep.find("### g1-t03")
        check(0 < i1 < i2 < i3, "1 blocks are in target order: %r" % ((i1, i2, i3),))
        check("FOUND: off by one in Parse" in rep and "evidence: a.go line 4" in rep, "1 the found block")
        check("Outcome: ok" not in rep, "1 the runner's own header lines are not in the block")
        check("Held: empty result (rc=0)" in rep, "1 the held block names the reason")
    check(not [n for n in os.listdir(os.path.join(h.root, "groups")) if ".tmp" in n], "1 a temporary file was left behind")
    # a rerun gives the same bytes; a changed job changes the report
    rc2, _, _ = h.fanin("g1")
    check(rc2 == 0 and h.report("g1") == rep, "1 a rerun changed the report")
    h.close()

    # 2: a waiting job: exit 3, the report is still written
    h = Home()
    h.group("g2", [tg(1, "internal/a", "one", "g2-t01"), tg(2, "internal/a", "two", "g2-t02"), tg(3, "internal/a", "three", "g2-t03")])
    h.job("done", "g2-t01"); h.log("g2-t01", "FOUND: x\n")
    h.job("pending", "g2-t02")
    h.job("running", "g2-t03")
    rc, out, err = h.fanin("g2")
    rep = h.report("g2")
    check(rc == 3, "2 waiting jobs: exit %d" % rc)
    check(rep is not None and "| 2 | internal/a: two | g2-t02 | waiting |" in rep and "| 3 | internal/a: three | g2-t03 | waiting |" in rep, "2 rows")
    check(rep is not None and "Complete: no (2 of 3 jobs still waiting)" in rep, "2 summary: %r" % (rep or "")[:300])
    check(rep is not None and "Waiting: the job is pending." in rep and "Waiting: the job is running." in rep, "2 waiting blocks")
    # the job is not in the queue at all: waiting too
    h.group("g2b", [tg(1, "internal/a", "one", "g2b-t01")])
    rc, _, _ = h.fanin("g2b")
    check(rc == 3 and "not in the queue" in (h.report("g2b") or ""), "2b a job that is nowhere is waiting: exit %d" % rc)
    h.close()

    # 3: a report-only continuation stands for its parent
    h = Home()
    h.group("g3", [tg(1, "internal/a", "one", "g3-t01"), tg(2, "internal/a", "two", "g3-t02"), tg(3, "internal/a", "three", "g3-t03"),
                   tg(4, "internal/a", "four", "g3-t04")])
    h.job("done", "g3-t01"); h.log("g3-t01", "no verdict, the run was cut\n"); h.cut("g3-t01")
    h.job("done", "g3-t01-rpt"); h.log("g3-t01-rpt", "FOUND: reported from the progress blocks\n")
    h.job("done", "g3-t02"); h.cut("g3-t02")
    h.job("pending", "g3-t02-rpt")
    h.job("done", "g3-t03"); h.cut("g3-t03"); h.job("held", "g3-t03-rpt"); h.reason("g3-t03-rpt", "empty result (rc=3)")
    h.job("done", "g3-t04"); h.log("g3-t04", "NOTHING: covered\n")
    rc, out, err = h.fanin("g3")
    rep = h.report("g3")
    check(rc == 3, "3 a pending continuation keeps the group waiting: exit %d (%s)" % (rc, err))
    check(rep is not None and "| 1 | internal/a: one | g3-t01 (via g3-t01-rpt) | found |" in rep, "3 the continuation's result stands for its parent: %r" % ((rep or "")[:600],))
    check(rep is not None and "FOUND: reported from the progress blocks" in rep and "no verdict, the run was cut" not in rep, "3 the parent's own text is not used")
    check(rep is not None and "| 2 | internal/a: two | g3-t02 (via g3-t02-rpt) | waiting |" in rep, "3 a waiting continuation")
    check(rep is not None and "| 3 | internal/a: three | g3-t03 (via g3-t03-rpt) | held |" in rep and "Held: empty result (rc=3)" in rep, "3 a held continuation")
    check(rep is not None and "| 4 | internal/a: four | g3-t04 | nothing |" in rep, "3 a job without a continuation")
    h.close()
    # a continuation whose result is a mechanical report (report.md)
    h = Home()
    h.group("g3m", [tg(1, "internal/a", "one", "g3m-t01")])
    h.job("done", "g3m-t01"); h.cut("g3m-t01"); h.job("done", "g3m-t01-rpt")
    h.report_md("g3m-t01-rpt", "NOTHING: (mechanical, PARTIAL) 2 blocks written, none FOUND; the run was cut at its turn limit\n| STEP 1: DONE a\n")
    rc, _, _ = h.fanin("g3m")
    rep = h.report("g3m") or ""
    check(rc == 0 and "| 1 | internal/a: one | g3m-t01 (via g3m-t01-rpt) | nothing |" in rep and "(mechanical, PARTIAL)" in rep, "3m a mechanical report: exit %d %r" % (rc, rep[:300]))
    h.close()

    # 4: one job for several targets (areas, off): the block is shown once
    h = Home()
    h.group("g4", [tg(1, "internal/a/x", "one", "g4-t01"), tg(2, "internal/a/y", "two", "g4-t01"), tg(3, "cmd/t", "three", "g4-t02")], fanout="areas")
    h.job("done", "g4-t01"); h.log("g4-t01", "FOUND: shared\n")
    h.job("done", "g4-t02"); h.log("g4-t02", "NOTHING: n\n")
    rc, _, _ = h.fanin("g4")
    rep = h.report("g4") or ""
    check(rc == 0 and rep.count("### g4-t01") == 1 and "### g4-t01 (target 1, 2): found" in rep, "4 a shared job's block: %r" % rep[-400:])
    check("| 1 | internal/a/x: one | g4-t01 | found |" in rep and "| 2 | internal/a/y: two | g4-t01 | found |" in rep, "4 both rows name the job")
    h.close()

    # 5: verdict rules: marks, labels, the last verdict wins; text with no verdict line is "no verdict", not found
    h = Home()
    cases = [("**FOUND:** a bug", "found"), ("Verdict: NOTHING", "nothing"), ("- NOTHING: all clear", "nothing"),
             ("FOUND: first\nNOTHING: second", "nothing"), ("NOTHING: first\nFOUND: second", "found"),
             ("Report: **FOUND**", "found"), ("we found nothing: really", "no verdict"), ("> `NOTHING: quoted`", "nothing")]
    tgs = []
    for i, (text, _) in enumerate(cases, 1):
        jid = "g5-t%02d" % i
        h.job("done", jid); h.log(jid, text + "\n")
        tgs.append(tg(i, "internal/a", "case %d" % i, jid))
    h.group("g5", tgs)
    h.fanin("g5")
    rep = h.report("g5") or ""
    for i, (text, want) in enumerate(cases, 1):
        check("| %d | internal/a: case %d | g5-t%02d | %s |" % (i, i, i, want) in rep, "5 %r should be %s" % (text, want))
    h.close()

    # 6: result text is data: fenced longer than any backtick run, never executed, control characters dropped
    h = Home()
    marker = os.path.join(h.root, "PWNED")
    hostile = ("FOUND: $(touch %s) `touch %s` %%s %%n\n" % (marker, marker)) + "```\n## fake heading\n````\n" + "bell" + chr(1) + chr(7) + "end\n"
    h.group("g6", [tg(1, "internal/a", "a | b `c`", "g6-t01")])
    h.job("done", "g6-t01"); h.log("g6-t01", hostile)
    rc, _, _ = h.fanin("g6")
    rep = h.report("g6") or ""
    check(rc == 0 and not os.path.exists(marker), "6 a command in the result text ran")
    check("$(touch " in rep and "`touch " in rep and "%s %n" in rep, "6 the result text is not kept as typed")
    check("`````" in rep, "6 the fence is not longer than the longest backtick run in the text")
    check("bellend" in rep and chr(1) not in rep and chr(7) not in rep, "6 control characters were not dropped")
    check("| 1 | internal/a: a \\| b `c` | g6-t01 | found |" in rep, "6 the table cell is not escaped: %r" % rep[:400])
    h.close()

    # 7: a long block is cut at 20000 characters with a note
    h = Home()
    h.group("g7", [tg(1, "internal/a", "long", "g7-t01")])
    h.job("done", "g7-t01"); h.log("g7-t01", "FOUND: " + "q" * 25000 + "\n")
    h.fanin("g7")
    rep = h.report("g7") or ""
    # the first 20000 characters are "FOUND: " (7 characters) and 19993 q
    check(rep.count("q") == 19993 and "[cut: the result is 25007 characters; the first 20000 are shown]" in rep,
          "7 the long block: %d q, note: %r" % (rep.count("q"), rep[-120:]))
    h.group("g7b", [tg(1, "internal/a", "exact", "g7b-t01")])
    h.job("done", "g7b-t01"); h.log("g7b-t01", "q" * 20000 + "\n")
    h.fanin("g7b")
    check("[cut:" not in (h.report("g7b") or "") and (h.report("g7b") or "").count("q") == 20000, "7 a block of exactly 20000 characters was cut")
    h.close()

    # 8: --queue and --runs name other folders; a symlinked result is not read
    h = Home()
    q2, r2 = os.path.join(h.root, "q2"), os.path.join(h.root, "r2")
    for d in ("pending", "running", "done", "held"):
        os.makedirs(os.path.join(q2, d))
    os.makedirs(os.path.join(r2, "g8-t01"))
    with open(os.path.join(q2, "done", "2-1-20261201120000-g8-t01.job"), "w") as f:
        f.write("x\n")
    with open(os.path.join(r2, "g8-t01", "g8-t01.log"), "w") as f:
        f.write("---\nFOUND: from the other folder\n")
    h.group("g8", [tg(1, "internal/a", "one", "g8-t01")])
    rc, _, _ = h.fanin("g8", "--queue", q2, "--runs", r2)
    check(rc == 0 and "from the other folder" in (h.report("g8") or ""), "8 --queue and --runs were not used: exit %d" % rc)
    secret = os.path.join(h.root, "secret.txt")
    with open(secret, "w") as f:
        f.write("FOUND: secret outside\n")
    link = os.path.join(r2, "g8-t01", "report.md")
    try:
        os.symlink(secret, link)
        linked = True
    except (OSError, NotImplementedError, AttributeError):
        linked = False
    if linked:
        h.fanin("g8", "--queue", q2, "--runs", r2)
        check("secret outside" not in (h.report("g8") or "") and "from the other folder" in (h.report("g8") or ""), "8 a symlinked result file was read")
    else:
        skip("8 no symlinks here: the symlinked result file case did not run")
    h.close()

    # 9: bad input: exit 1, nothing written
    h = Home()
    h.group("g9", [tg(1, "internal/a", "one", "g9-t01")])
    cases = [
        ("a missing group", ["--group", "nope"]),
        ("a group id with a path in it", ["--group", "../g9"]),
        ("an upper-case group id", ["--group", "G9"]),
        ("an empty group id", ["--group", ""]),
    ]
    for what, args in cases:
        r = subprocess.run([sys.executable, "-I", FANIN, "--home", h.root] + args, capture_output=True, text=True, encoding="utf-8")
        check(r.returncode == 1, "9 %s: exit %d" % (what, r.returncode))
    r = subprocess.run([sys.executable, "-I", FANIN, "--home", os.path.join(h.root, "nothere"), "--group", "g9"], capture_output=True, text=True, encoding="utf-8")
    check(r.returncode == 1, "9 a home that is not a folder: exit %d" % r.returncode)
    r = subprocess.run([sys.executable, "-I", FANIN, "--group", "g9"], capture_output=True, text=True, encoding="utf-8")
    check(r.returncode == 1, "9 no --home: exit %d" % r.returncode)
    with open(os.path.join(h.root, "groups", "bad.json"), "w") as f:
        f.write("not json")
    check(h.fanin("bad")[0] == 1 and h.report("bad") is None, "9 a group file that is not JSON")
    h.group("wrongid", [tg(1, "internal/a", "one", "wrongid-t01")])
    os.replace(os.path.join(h.root, "groups", "wrongid.json"), os.path.join(h.root, "groups", "other.json"))
    check(h.fanin("other")[0] == 1, "9 a group file that names another id")
    for jid in ("../x", "a/b", "A-B", "", "x" * 61):
        h.group("hostile", [tg(1, "internal/a", "one", jid)])
        check(h.fanin("hostile")[0] == 1 and h.report("hostile") is None, "9 a job id %r in the group file was accepted" % jid)
    h.group("empty", [])
    check(h.fanin("empty")[0] == 1, "9 a group with no targets")
    with open(os.path.join(h.root, "groups", "badtarget.json"), "w") as f:
        json.dump({"version": 1, "id": "badtarget", "targets": [{"job": "badtarget-t01"}]}, f)
    check(h.fanin("badtarget")[0] == 1, "9 a target with no package or text")
    check(not os.path.exists(os.path.join(h.root, "..", "g9.report.md")), "9 a report was written outside groups/")
    h.close()

    # 10: "no verdict": a finished job with text but no verdict line, one with no report at all, a blank report.md
    h = Home()
    h.group("g10", [tg(1, "internal/a", "crashed", "g10-t01"), tg(2, "internal/a", "silent", "g10-t02"),
                    tg(3, "internal/a", "blank", "g10-t03"), tg(4, "internal/a", "fine", "g10-t04")])
    h.job("done", "g10-t01"); h.log("g10-t01", "Traceback (most recent call last): the model server died\n")
    h.job("done", "g10-t02")  # done, and no report.md and no log
    h.job("done", "g10-t03"); h.report_md("g10-t03", "  \n\n"); h.log("g10-t03", "NOTHING: the log says so\n")
    h.job("done", "g10-t04"); h.log("g10-t04", "FOUND: x\n")
    rc, _, _ = h.fanin("g10")
    rep = h.report("g10") or ""
    check(rc == 0, "10 no verdict still counts as finished: exit %d" % rc)
    check("| 1 | internal/a: crashed | g10-t01 | no verdict |" in rep, "10 text without a verdict line: %r" % rep[:500])
    check("the model server died" in rep, "10 the no-verdict text is shown")
    check("| 2 | internal/a: silent | g10-t02 | no verdict |" in rep and "left no report text" in rep, "10 a done job with no report at all")
    check("| 3 | internal/a: blank | g10-t03 | nothing |" in rep and "the log says so" in rep, "10 a blank report.md falls back to the log")
    check("| 4 | internal/a: fine | g10-t04 | found |" in rep, "10 a job with a verdict")
    check("no verdict 2" in rep and "Complete: yes, but 2 target(s) have no verdict" in rep, "10 the summary says so: %r" % rep[:400])
    h.close()

    # 11: a -rpt job is a continuation only when the parent's report-cut.txt names it
    h = Home()
    h.group("g11", [tg(1, "internal/a", "one", "g11-t01"), tg(2, "internal/a", "two", "g11-t02"), tg(3, "internal/a", "three", "g11-t03")])
    h.job("done", "g11-t01"); h.log("g11-t01", "NOTHING: the real result\n")
    h.job("done", "g11-t01-rpt"); h.log("g11-t01-rpt", "FOUND: a stale continuation nobody named\n")   # no report-cut.txt
    h.job("pending", "g11-t02")
    h.job("done", "g11-t02-rpt"); h.log("g11-t02-rpt", "FOUND: planted\n"); h.cut("g11-t02", "g11-t09-rpt")  # names another id
    h.job("done", "g11-t03"); h.log("g11-t03", "NOTHING: n\n")
    h.job("pending", "g11-t03-rpt"); h.cut("g11-t03")  # named: the pending continuation stands for the parent
    rc, _, _ = h.fanin("g11")
    rep = h.report("g11") or ""
    check("| 1 | internal/a: one | g11-t01 | nothing |" in rep and "stale continuation" not in rep, "11 an unnamed -rpt replaced its job: %r" % rep[:500])
    check("| 2 | internal/a: two | g11-t02 | waiting |" in rep and "planted" not in rep, "11 a -rpt named for another id replaced its job")
    check("| 3 | internal/a: three | g11-t03 (via g11-t03-rpt) | waiting |" in rep and rc == 3, "11 a named continuation does not stand for its job (exit %d)" % rc)
    h.close()

    # 12: load_group enforces the enqueuer's limits; a trailing newline never passes
    h = Home()
    many = [tg(i, "internal/a", "t%d" % i, "g12-t%02d" % i) for i in range(1, 52)]
    h.group("g12", many)
    check(h.fanin("g12")[0] == 1 and h.report("g12") is None, "12 51 targets were accepted")
    h.group("g12", many[:50])
    check(h.fanin("g12")[0] in (0, 3), "12 50 targets were refused")
    h.group("g12b", [tg(1, "internal/a", "one", "other-t01")])
    check(h.fanin("g12b")[0] == 1 and h.report("g12b") is None, "12 another group's job id was accepted")
    h.group("g12c", [tg(1, "internal/a", "one", "g12c-t01"), tg(2, "internal/b", "one", "g12c-t02")])
    check(h.fanin("g12c")[0] in (0, 3), "12 the same target text in two packages is not a duplicate")
    h.group("g12d", [tg(1, "internal/a", "same", "g12d-t01"), tg(2, "internal/a", "same", "g12d-t02")])
    check(h.fanin("g12d")[0] == 1 and h.report("g12d") is None, "12 a duplicate target was accepted")
    h.group("g12e", [tg(1, "internal/a", "x" * 301, "g12e-t01")])
    check(h.fanin("g12e")[0] == 1, "12 a 301-character target was accepted")
    h.group("g12f", [tg(1, "internal/" + "a" * 200, "x", "g12f-t01")])
    check(h.fanin("g12f")[0] == 1, "12 a 209-character package was accepted")
    h.group("g12g", [tg(1, "internal/a", "x", "g12g-t01\n")])
    check(h.fanin("g12g")[0] == 1, "12 a job id with a trailing newline was accepted")
    h.group("g12h", [tg(1, "internal/a", "x", "g12h-t00")])
    check(h.fanin("g12h")[0] == 1, "12 job number 00 was accepted")
    # a file over 4 MiB whose first 4 MiB is valid JSON is refused, not read cut
    path = os.path.join(h.root, "groups", "g12i.json")
    with open(path, "w", encoding="utf-8") as f:
        json.dump({"version": 1, "id": "g12i", "targets": [tg(1, "internal/a", "x", "g12i-t01")]}, f)
        f.write(" " * ((4 << 20) + 16))
    check(h.fanin("g12i")[0] == 1 and h.report("g12i") is None, "12 an oversize group file was read cut")
    r = subprocess.run([sys.executable, "-I", FANIN, "--home", h.root, "--group", "g12j\n"], capture_output=True, text=True, encoding="utf-8")
    check(r.returncode == 1, "12 a group id with a trailing newline: exit %d" % r.returncode)
    h.close()

    print("test_drafts_fanin: %d passed, %d failed, %d skipped (%s)" % (passed[0], len(failures), len(skipped), FANIN))
    for s in skipped:
        print("  skipped: " + s)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
