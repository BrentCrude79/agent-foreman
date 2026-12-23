r"""Machine grader for the local-model drafting pipeline. No model involved.

Usage (always with python -I):
  python -I drafts_grade.py job <OUT> <id> <pkg> <files,comma> <run-regex> <cover.json> <worktree>
  python -I drafts_grade.py combine <OUT> <BASE> <TAG>

job: writes <OUT>/<id>.grade.json with verdict ACCEPT or HOLD and the reasons. ACCEPT needs: exactly one new
test file in <pkg> named for the job; gofmt and vet clean; no forbidden calls; the package's tests pass; the
new tests pass 3 times; at least one sampled operator flip in the target files is caught by the new tests
alone; and at least one target function's coverage rises above the sweep's value.
Where it runs: git status, the safety gate, the forbidden check and gofmt run locally first; then, when
DRAFTS_REMOTE_HOST is set, vet, the package tests, the stable runs and the mutants run on the remote test host
through remote_grade.py. If the host is down or its runner refuses, the job is graded locally instead, and
grade.json's "host" says why. DRAFTS_GRADE_HOST=local grades locally without trying the remote host.
The forbidden check reads its raw-text rule (secret and path words) from the list file named by
DRAFTS_LIST_FORBIDDEN_RAW; a missing list refuses (the grader stops, so no verdict is written).
combine: copies every ACCEPT file into a worktree at <BASE> (branch worker/drafts-auto-<TAG>), checks and
runs them, commits locally there, and writes <OUT>/summary.md for the reviewer's morning read.
"""
import bisect
import glob
import json
import os
import re
import subprocess
import sys
import tempfile
import time

TOOLS = os.path.dirname(os.path.abspath(__file__))


def _conf(key, default=""):
    """A setting: the environment first, then drafts.env (the file named by DRAFTS_ENV, else the one beside this
    script). Lines are KEY=VALUE or KEY="VALUE"; $HOME and ~ expand."""
    if key in os.environ:
        return os.environ[key]
    path = os.environ.get("DRAFTS_ENV") or os.path.join(TOOLS, "drafts.env")
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                m = re.match(r"\s*(?:export\s+)?%s=(.*?)\s*$" % re.escape(key), line)
                if m:
                    v = m.group(1)
                    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                        v = v[1:-1]
                    return os.path.expanduser(os.path.expandvars(v))
    except OSError:
        pass
    return default


def _default_repo():
    """The default repository: DRAFTS_REPO (tests), else the first path in DRAFTS_REPOS (key=path pairs)."""
    if _conf("DRAFTS_REPO"):
        return _conf("DRAFTS_REPO")
    pairs = [p.split("=", 1) for p in _conf("DRAFTS_REPOS").split() if "=" in p]
    if not pairs:
        raise SystemExit("no repository: set DRAFTS_REPOS")
    return pairs[0][1]


# The model's files pass the safety gate before anything here runs them, and every go run gets no module or
# toolchain downloads, no cgo and a dead HTTP proxy.
GATE_ENV = dict(os.environ, GOFLAGS="-mod=readonly -buildvcs=false", GOPROXY="off", GOTOOLCHAIN="local", CGO_ENABLED="0",
                GOSUMDB="off", GOWORK="off", GOENV="off", HTTP_PROXY="http://127.0.0.1:9", HTTPS_PROXY="http://127.0.0.1:9",
                ALL_PROXY="http://127.0.0.1:9", NO_PROXY="")
if os.name == "nt":  # below-normal priority for this process and every go and test it starts
    import ctypes
    ctypes.windll.kernel32.SetPriorityClass(ctypes.windll.kernel32.GetCurrentProcess(), 0x4000)
# Worker tests must not show windows or send input on the desktop, so those calls are held too.
# t.Setenv is not in this list; drafts_gate.py allows only t.Setenv with a name that has the configured prefix.
# The forbidden check reads Go identifiers in the code, with comments and strings blanked by masked(), instead of
# substrings of the raw line (a bool field named httpListener must not be held):
#  - API words: an identifier that begins with one (Listen, ListenAndServe, Listener, Dialer, DialContext,
#    NewServerConfig, ...), or a call of an identifier that holds one after a prefix (startListener(t),
#    mustDial(...)) unless it is a bare call of a top-level function this file declares; a field, variable or
#    type that only holds one after a prefix (httpListener, noListener) is not held, and neither is the name
#    in a func declaration (func TestDialRemote, a fake clock's func (c *clock) Sleep): its body is checked.
#  - Window and input words: anywhere in an identifier, as before (procSendInput.Call is the usual Go name for
#    a user32 call, and no harmless identifier holds these words).
#  - Selectors: as before, now also with a space before the dot or a newline or comment after it.
#  - Path and secret words are about literals: the raw line, strings and comments included, as before.
FORBIDDEN_API = ("Sleep", "Getenv", "LookupEnv", "Listen", "Dial", "NewServer", "UserHomeDir")
FORBIDDEN_WIN = re.compile(r"ShowWindow|swShow|SW_SHOW|SetForegroundWindow|SendInput|keybd_event|mouse_event")
FORBIDDEN_SEL = re.compile(r"t[ \t]*\.\s*Skip|os[ \t]*\.\s*Setenv|http[ \t]*\.\s*Get")
_RAW = None


def forbidden_raw():
    """The raw-text rule (path and secret words, matched against whole lines, comments and strings included), from
    the list file named by DRAFTS_LIST_FORBIDDEN_RAW (regex fragments, one per line; blank and # lines ignored).
    A missing or unreadable list raises: the grader stops and no verdict is written."""
    global _RAW
    if _RAW is None:
        path = _conf("DRAFTS_LIST_FORBIDDEN_RAW")
        if not path:
            raise RuntimeError("the list DRAFTS_LIST_FORBIDDEN_RAW is not configured")
        with open(path, encoding="utf-8") as f:
            pats = [ln.strip() for ln in f.read().splitlines() if ln.strip() and not ln.lstrip().startswith("#")]
        if not pats:
            raise RuntimeError("the list DRAFTS_LIST_FORBIDDEN_RAW is empty")
        _RAW = re.compile("|".join("(?:%s)" % p for p in pats))
    return _RAW


IDENT = re.compile(r"\w+")
FUNC_DECL = re.compile(r"(?<!\w)func\s*(?:\([^()]*\)\s*)?\Z")
# A fake sleeper put in a field is not held: a struct literal key
# (Sleep: fake) or a field set (m.Sleep = fake). Neither runs anything; the fake's body is still checked, and
# time.Sleep as a value or a call stays held. A selector call of a method this file declares with Sleep in its
# name (c.eqSleeps(t, n)) is not held either; its body is checked here.
METHOD_NAME = re.compile(r"(?<!\w)func\s*\([^()]*\)\s*(\w+)\s*[\[(]")
SLEEP_KEY = re.compile(r"[ \t]*:(?!=)")
SLEEP_SET = re.compile(r"[ \t]*=(?!=)")
FUNC_NAME = re.compile(r"(?<!\w)func\s+(\w+)\s*[\[(]")
FLIPS = {"<=": "<", "<": "<=", ">=": ">", ">": ">=", "==": "!=", "!=": "==", "&&": "||", "||": "&&"}
OP = re.compile(r"<<=|>>=|<<|>>|<-|&&|\|\||<=|>=|==|!=|<|>")
LIT = re.compile(r'"(?:\\.|[^"\\])*"|`[^`]*`|\'(?:\\.|[^\'\\])*\'')
MUTANTS = 30


# No go.work and no go settings file in GATE_ENV, and every git here runs with no hooks and no fsmonitor.
GIT_SAFE = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"]


def sh(args, cwd=None, timeout=900):
    if args[:1] == ["git"]:
        args = ["git"] + GIT_SAFE + list(args[1:])
    try:
        r = subprocess.run(args, cwd=cwd, capture_output=True, text=True, encoding="utf-8", errors="replace",
                           timeout=timeout, env=GATE_ENV)
        return r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired:
        return 124, "timeout"


class Local:
    """The grader's go commands on this machine, in the worktree itself."""
    host = "local"

    def __init__(self, wt):
        self.wt = wt

    def go(self, args, timeout=900):
        return sh(["go", "-C", self.wt] + args, timeout=timeout)

    def cover(self, pkg):
        fd, profile = tempfile.mkstemp(suffix=".cov")
        os.close(fd)
        try:
            rc, out = self.go(["test", "-count=1", "-timeout", "300s", "-coverprofile=" + profile, "./" + pkg + "/"])
            text = self.go(["tool", "cover", "-func=" + profile])[1] if rc == 0 else ""
        finally:
            os.remove(profile)
        return rc, out, text

    def flipped(self, rel, text, off, op, new, args):
        path = os.path.join(self.wt, rel)
        open(path, "w", encoding="utf-8", newline="").write(text[:off] + new + text[off + len(op):])
        try:
            return self.go(args)
        finally:
            open(path, "w", encoding="utf-8", newline="").write(text)

    def close(self):
        pass


def cover_parse(text):
    """`go tool cover -func` output -> {(file name, function): percent}."""
    funcs = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[-1].endswith("%") and ":" in parts[0]:
            path = parts[0].split(":")[0]
            funcs[(path.rsplit("/", 1)[-1], parts[1])] = float(parts[-1][:-1])
    return funcs


def masked(text):
    """The text with comments, strings and rune literals blanked (same length, newlines kept), scanned in order
    so an apostrophe in a comment never hides code."""
    out, i, n = list(text), 0, len(text)
    while i < n:
        c = text[i]
        if c == '"' or c == "'":
            j = i + 1
            while j < n and text[j] != c and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            end = j + 1
        elif c == "`":
            j = text.find("`", i + 1)
            end = n if j == -1 else j + 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            end = n if j == -1 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            end = n if j == -1 else j + 2
        else:
            i += 1
            continue
        for k in range(i, min(end, n)):
            if out[k] not in "\r\n":
                out[k] = " "
        i = end
    return "".join(out)


def forbidden_lines(text):
    """The stripped lines of a Go file that use a forbidden call or name (the FORBIDDEN_* rules), in order."""
    code = masked(text)
    starts = [0] + [i + 1 for i, c in enumerate(text) if c == "\n"]
    hits = set()

    def mark(a, b):  # every line the span [a, b) touches
        hits.update(range(bisect.bisect_right(starts, a) - 1, bisect.bisect_right(starts, max(a, b - 1))))

    local = set(FUNC_NAME.findall(code))  # top-level functions this file declares (their bodies are checked here)
    methods = set(METHOD_NAME.findall(code))  # methods this file declares (their bodies are checked here)
    for m in IDENT.finditer(code):
        name = m.group(0)
        if name[0].isdigit() or not any(w in name for w in FORBIDDEN_API):
            continue
        if FUNC_DECL.search(code, max(0, m.start() - 300), m.start()):
            continue  # a declared name (a fake clock's Sleep method) runs nothing; its body is checked
        k = m.start() - 1
        while k >= 0 and code[k].isspace():
            k -= 1
        selector = k >= 0 and code[k] == "."
        if name.startswith("Sleep") and (SLEEP_SET if selector else SLEEP_KEY).match(code, m.end()):
            continue  # a fake sleeper put in a field (Sleep: fake, m.Sleep = fake)
        if name.startswith(FORBIDDEN_API):
            mark(m.start(), m.end())
        elif code[m.end():m.end() + 80].lstrip(" \t").startswith("("):
            if selector and "Sleep" in name and name in methods:
                continue  # this file's own helper method (c.eqSleeps(t, n)); its body is checked
            if name not in local or selector:  # a bare call of this file's own function is
                mark(m.start(), m.end())       # fine; a selector call may be another type's
    for rule in (FORBIDDEN_WIN, FORBIDDEN_SEL):
        for m in rule.finditer(code):
            mark(m.start(), m.end())
    lines = text.split("\n")
    raw = forbidden_raw()
    hits.update(i for i, line in enumerate(lines) if raw.search(line))
    return [lines[i].strip() for i in sorted(hits)]


def sites(text):
    return [(m.start(), m.group(0)) for m in OP.finditer(masked(text)) if m.group(0) in FLIPS]


def mutation(runner, wt, pkg, files, run_re, ranges):
    """Operator flips inside the functions whose coverage the new tests raised (ranges: file -> [(first,
    next function's first line)]), sampled down to MUTANTS; each run uses the new tests only. The sites are
    found in the local worktree; the runner applies each flip for one run and puts the file back."""
    candidates = []
    originals = {}
    for rel in files:
        text = open(os.path.join(wt, rel), encoding="utf-8", newline="").read()
        originals[rel] = text
        for off, op in sites(text):
            line = text.count("\n", 0, off) + 1
            if any(a <= line < b for a, b in ranges.get(rel, ())):
                candidates.append((rel, off, op))
    if len(candidates) > MUTANTS:
        step = len(candidates) / MUTANTS
        candidates = [candidates[int(i * step)] for i in range(MUTANTS)]
    valid = killed = 0
    for rel, off, op in candidates:
        rc, out = runner.flipped(rel, originals[rel], off, op, FLIPS[op],
                                 ["test", "./" + pkg + "/", "-count=1", "-failfast", "-timeout", "120s", "-run", run_re])
        if "[build failed]" in out or "[setup failed]" in out:
            continue
        if rc != 0 and not TEST_FAILED.search(out):
            continue  # go failed without a test failing; not a kill
        valid += 1
        killed += rc != 0
    return valid, killed


# A failing go test run says so: a --- FAIL line, a FAIL line for the package, or a panic (a timeout too).
TEST_FAILED = re.compile(r"^(--- FAIL|FAIL\b)|^panic: ", re.M)


def last_line(out):
    lines = out.strip().splitlines()
    return lines[-1] if lines else "(no output)"


def run_checks(runner, wt, pkg, files, run_re, cover_path):
    """vet, the package's tests with coverage, 3 stable runs of the new tests, mutants: (reasons, info)."""
    reasons, info = [], {}
    rc, vet = runner.go(["vet", "./" + pkg + "/"])
    if rc != 0:
        return ["vet: " + last_line(vet)[:160]], info
    rc, out, text = runner.cover(pkg)
    if rc != 0:
        return ["package tests fail: " + last_line(out)[:160]], info
    after = cover_parse(text)
    sweep = json.load(open(cover_path, encoding="utf-8"))["packages"].get(pkg, {}).get("funcs", [])
    gains = []
    ranges = {}
    for f in sweep:
        if f["file"] in files:
            now = after.get((f["file"].rsplit("/", 1)[-1], f["name"]))
            if now is not None and now > f["pct"]:
                gains.append("%s %.1f->%.1f" % (f["name"], f["pct"], now))
                later = [g["line"] for g in sweep if g["file"] == f["file"] and g["line"] > f["line"]]
                ranges.setdefault(f["file"], []).append((f["line"], min(later) if later else 10 ** 9))
    info["gains"] = gains
    if not gains:
        return ["no target function's coverage rose"], info
    rc, out = runner.go(["test", "./" + pkg + "/", "-count=3", "-run", run_re])
    if rc != 0:
        return ["new tests not stable over 3 runs"], info
    valid, killed = mutation(runner, wt, pkg, files, run_re, ranges)
    info["mutants"] = "%d/%d" % (killed, valid)
    if killed == 0:
        reasons.append("the new tests catch none of %d operator flips in the functions they cover" % valid)
    return reasons, info


def graded_on_host(wt, job, pkg, files, run_re, cover_path):
    """run_checks on the remote test host (DRAFTS_REMOTE_HOST); locally when it fails, is not set or
    DRAFTS_GRADE_HOST=local. Returns (reasons, info); info["host"] says where it ran and, after a fallback, why."""
    start = time.time()
    why = "no remote test host configured"
    if _conf("DRAFTS_GRADE_HOST") == "local":
        why = "DRAFTS_GRADE_HOST=local"
    elif _conf("DRAFTS_REMOTE_HOST"):
        held = ()  # catches nothing until remote_grade is imported
        try:
            if TOOLS not in sys.path:
                sys.path.append(TOOLS)
            import remote_grade
            held = remote_grade.Held
            runner = remote_grade.Remote(wt, job)
            try:
                reasons, info = run_checks(runner, wt, pkg, files, run_re, cover_path)
            finally:
                runner.close()
            info["host"] = "remote"
            info["grade_seconds"] = int(time.time() - start)
            return reasons, info
        except held:
            raise  # the shared job.lock is held: retry later, never a local fallback
        except Exception as e:  # anything on the remote path is never a test result: grade locally instead
            why = "remote: " + (str(e) or type(e).__name__)[:160]
            start = time.time()
    reasons, info = run_checks(Local(wt), wt, pkg, files, run_re, cover_path)
    info["host"] = "local (%s)" % why
    info["grade_seconds"] = int(time.time() - start)
    return reasons, info


def grade_job(out_dir, job, pkg, files, run_re, cover_path, wt):
    reasons, info = [], {"job": job, "pkg": pkg, "files": files, "worktree": wt}
    # The gate first: it checks the worktree's .git before any git runs there.
    rc, gate = sh([sys.executable, "-I", os.path.join(TOOLS, "drafts_gate.py"), "check", wt])
    status = ""
    if rc == 0:
        _, status = sh(["git", "-C", wt, "status", "--porcelain", "--untracked-files=all"])
    changed = [line[3:].strip() for line in status.splitlines() if line.strip()]
    nn = job[-2:]
    tag = job[2:-2]
    expected = re.compile(r"^%s/[^/]+_f%s%s_test\.go$" % (re.escape(pkg), tag, nn))
    new_files = [c for c in changed if expected.match(c)]
    if rc == 0 and (len(changed) != 1 or len(new_files) != 1):
        reasons.append("changes must be exactly one new %s/*_f%s%s_test.go file: %s" % (pkg, tag, nn, changed))
    info["file"] = new_files[0] if new_files else None
    if rc != 0:
        reasons.append("safety gate: " + gate.strip()[-200:])
        info["file"] = None  # nothing of it is run or copied
    if info["file"]:
        text = open(os.path.join(wt, info["file"]), encoding="utf-8", errors="replace").read()
        open(os.path.join(out_dir, job + "_test.go.txt"), "w", encoding="utf-8").write(text)
        info["tests"] = len(re.findall(r"^func Test", text, re.M))
        info["observed"] = [(i + 1, l.strip()) for i, l in enumerate(text.splitlines()) if "// observed:" in l]
        bad = forbidden_lines(text)
        if bad:
            reasons.append("forbidden: " + "; ".join(bad[:3]))
        _, fmt = sh(["gofmt", "-l", os.path.join(wt, info["file"])])
        if fmt.strip():
            reasons.append("gofmt")
    if not reasons:  # the model's file passed every check above locally; only now does anything run it
        try:
            more, extra = graded_on_host(wt, job, pkg, files, run_re, cover_path)
        except Exception as e:
            import remote_grade as _rg
            if isinstance(e, _rg.Held):
                # The shared job.lock is held: not graded, not a failure; retry later.
                info["verdict"] = "HELD"
                info["reasons"] = ["held: remote host busy"]
                json.dump(info, open(os.path.join(out_dir, job + ".grade.json"), "w", encoding="utf-8"), indent=1)
                print("GRADE %s HELD remote host busy" % job)
                return
            raise
        reasons += more
        info.update(extra)
    info["verdict"] = "ACCEPT" if not reasons else "HOLD"
    info["reasons"] = reasons
    json.dump(info, open(os.path.join(out_dir, job + ".grade.json"), "w", encoding="utf-8"), indent=1)
    print("GRADE %s %s %s" % (job, info["verdict"], "; ".join(reasons)))


def combine(out_dir, base, tag):
    grades = [json.load(open(p, encoding="utf-8")) for p in sorted(glob.glob(os.path.join(out_dir, "*.grade.json")))]
    accepted = [g for g in grades if g["verdict"] == "ACCEPT"]
    for g in accepted:  # checked again: a file that changed after grading is not copied
        rc, _ = sh([sys.executable, "-I", os.path.join(TOOLS, "drafts_gate.py"), "check", g["worktree"]])
        if rc != 0:
            g["verdict"], g["reasons"] = "HOLD", ["safety gate refused at combine"]
    accepted = [g for g in grades if g["verdict"] == "ACCEPT"]
    REPO = _default_repo()
    wt = os.path.join(REPO, ".claude", "worktrees", "cc-fa%s-combined" % tag)
    branch = "worker/drafts-auto-%s" % tag
    sh(["git", "-C", REPO, "worktree", "remove", "--force", wt])
    sh(["git", "-C", REPO, "branch", "-D", branch])
    sh(["git", "-C", REPO, "worktree", "add", "-q", "-b", branch, wt, base])
    results = []
    for g in accepted:
        src = os.path.join(g["worktree"], g["file"])
        dst = os.path.join(wt, g["file"])
        open(dst, "w", encoding="utf-8", newline="").write(open(src, encoding="utf-8", newline="").read())
    pkgs = sorted({g["pkg"] for g in accepted})
    for pkg in pkgs:
        rc, out = sh(["go", "-C", wt, "test", "./" + pkg + "/", "-count=1", "-run", "^TestF%s" % tag])
        results.append((pkg, "ok" if rc == 0 else "FAIL " + out.strip().splitlines()[-1][:120]))
    commit = ""
    if accepted and all(r[1] == "ok" for r in results):
        sh(["git", "-C", wt, "add", "--"] + [g["file"] for g in accepted])
        rc, _ = sh(["git", "-C", wt, "commit", "-q", "-m",
                    "Tests only: automatic batch %s (%d files, machine-graded)" % (tag, len(accepted))])
        if rc == 0:
            _, commit = sh(["git", "-C", wt, "rev-parse", "--short", "HEAD"])
    lines = ["# Automatic batch %s (base %s)" % (tag, base), "",
             "Combined commit: %s on %s (%d accepted of %d graded)" % (commit.strip() or "NONE", branch,
                                                                     len(accepted), len(grades)), "",
             "| Job | Package | Tests | Mutants caught | Coverage gains | Verdict | Observed |",
             "|---|---|---|---|---|---|---|"]
    for g in grades:
        lines.append("| %s | %s | %s | %s | %s | %s | %d |" % (
            g["job"], g["pkg"], g.get("tests", "-"), g.get("mutants", "-"), ", ".join(g.get("gains", []))[:120] or "-",
            g["verdict"] + ("" if g["verdict"] == "ACCEPT" else ": " + "; ".join(g["reasons"])[:120]),
            len(g.get("observed", []))))
    lines += ["", "## Package runs in the combined tree"] + ["- %s: %s" % r for r in results]
    lines += ["", "## Observed lines (possible bugs; read each)"]
    for g in grades:
        for n, text in g.get("observed", []):
            lines.append("- %s %s:%d %s" % (g["job"], g.get("file"), n, text))
    open(os.path.join(out_dir, "summary.md"), "w", encoding="utf-8", newline="\n").write("\n".join(lines) + "\n")
    print("combined %d accepted; commit %s" % (len(accepted), commit.strip() or "NONE"))


if __name__ == "__main__":
    if sys.argv[1] == "job":
        grade_job(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5].split(","), sys.argv[6], sys.argv[7], sys.argv[8])
    elif sys.argv[1] == "combine":
        combine(sys.argv[2], sys.argv[3], sys.argv[4])
