"""Python half of test-envh.sh: GATE_ENV, the git flags and the order in drafts_grade.py, and the git flags in
remote_grade.py's snapshot. Prints PASS/FAIL lines.  python -I test_envh.py GRADER RGRADE WORKTREE"""
import importlib.machinery
import importlib.util
import os
import sys

sys.dont_write_bytecode = True
grader_path, rgrade_path, wt = sys.argv[1], sys.argv[2], sys.argv[3]
failed = 0


def check(cond, name):
    global failed
    print(("PASS " if cond else "FAIL ") + name)
    if not cond:
        failed += 1


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path, loader=importlib.machinery.SourceFileLoader(name, path))
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


fg = load("fg_under_test", grader_path)
check(fg.GATE_ENV.get("GOWORK") == "off" and fg.GATE_ENV.get("GOENV") == "off", "GATE_ENV has GOWORK=off and GOENV=off")
check(fg.GATE_ENV.get("GOFLAGS") == "-mod=readonly -buildvcs=false", "GATE_ENV GOFLAGS: %r" % fg.GATE_ENV.get("GOFLAGS"))

# sh(): every git gets the flags; other commands are untouched
seen = []


class R:
    returncode, stdout, stderr = 0, "", ""


real_run = fg.subprocess.run
fg.subprocess.run = lambda args, **kw: seen.append((list(args), kw.get("env"))) or R()
fg.sh(["git", "-C", wt, "status"])
fg.sh(["go", "-C", wt, "env"])
fg.subprocess.run = real_run
git_args, git_env = seen[0]
check(git_args[:5] == ["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"] and git_args[5:] == ["-C", wt, "status"],
      "sh() gives git no hooks and no fsmonitor: %s" % git_args[:6])
check(seen[1][0] == ["go", "-C", wt, "env"] and seen[1][1].get("GOWORK") == "off", "sh() leaves go's args alone and uses GATE_ENV")

# grade_job: the gate runs before any git in the worktree; a refused gate means no git there at all
calls = []


def fake_sh(rc_gate):
    def f(args, cwd=None, timeout=900):
        calls.append(list(args))
        if len(args) > 2 and str(args[2]).endswith("drafts_gate.py"):
            return rc_gate, "refused: test"
        return 0, ""
    return f


real_sh = fg.sh
out = os.path.join(os.path.dirname(wt), "gj-out")
os.makedirs(out, exist_ok=True)
for rc_gate in (3, 0):
    calls.clear()
    fg.sh = fake_sh(rc_gate)
    try:
        fg.grade_job(out, "fqx0101", "a", "a/a.go", "-", "", wt)
    except Exception:  # the job is not real; only the order of the calls matters
        pass
    fg.sh = real_sh
    kinds = ["gate" if len(c) > 2 and str(c[2]).endswith("drafts_gate.py") else c[0] for c in calls]
    if rc_gate:
        check(kinds[:1] == ["gate"] and "git" not in kinds, "refused gate: no git ran in the worktree: %s" % kinds)
    else:
        check(kinds[:2] == ["gate", "git"], "passed gate: the gate runs before git status: %s" % kinds)

# remote_grade.snapshot: its git ls-files gets the flags
rg = load("rg_under_test", rgrade_path)
got = []


class Bad:
    returncode, stdout, stderr = 1, b"", b""


rg.subprocess.run = lambda args, **kw: got.append(list(args)) or Bad()
try:
    rg.snapshot(wt, os.path.join(out, "x.tar"))
except Exception:
    pass
rg.subprocess.run = real_run
check(bool(got) and got[0][:5] == ["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"],
      "remote snapshot git has no hooks and no fsmonitor: %s" % (got[0][:5] if got else None))
sys.exit(1 if failed else 0)
