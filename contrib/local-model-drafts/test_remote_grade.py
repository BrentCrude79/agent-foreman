r"""Tests for remote_grade.py and drafts_grade.py's runner split (remote or local grading). Plain asserts.

  python -I test_remote_grade.py [--grader PATH] [--live]

--grader tests another copy of drafts_grade.py (drafts_grade.py.new before it is moved in). --live also runs
grade-go.ps1 on the remote test host (DRAFTS_REMOTE_HOST) against a tiny Go module: prep, go, a flip and its put-back, the refusals, clean.
"""
import base64
import importlib.machinery
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.append(HERE)
# Settings for the test: no drafts.env, the example skip list, a stub host name (nothing is ever contacted).
_tmp_env = tempfile.mkdtemp()
open(os.path.join(_tmp_env, "none.env"), "w").close()
os.environ["DRAFTS_ENV"] = os.path.join(_tmp_env, "none.env")
os.environ["DRAFTS_LIST_REMOTE_SKIP"] = os.path.join(HERE, "lists", "remote-skip.txt")
os.environ["DRAFTS_REMOTE_HOST"] = "stub-host"
import remote_grade  # noqa: E402

fails, count = [], [0]


def check(ok, what):
    count[0] += 1
    if not ok:
        fails.append(what)


def load(path):
    loader = importlib.machinery.SourceFileLoader("grade_under_test", path)
    mod = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(mod)
    return mod


def decode(enc):
    return base64.b64decode(enc).decode("utf-16-le")


def git(repo, *args):
    return subprocess.run(["git", "-C", repo] + list(args), capture_output=True, text=True)


def unit(fg):
    # The exclusions come from the list; remote-gotest.sh builds the same pattern from the same list.
    lines = [ln.strip() for ln in open(os.environ["DRAFTS_LIST_REMOTE_SKIP"], encoding="utf-8").read().splitlines()
             if ln.strip() and not ln.lstrip().startswith("#")]
    check(remote_grade.skip_pattern() == "|".join(lines) and lines, "skip pattern differs from the list")
    for name, skip in (("docs/a.md", True), ("internal/x/key_private.go", True), ("example_private.go", True),
                       ("a/.env", True), ("a/b.keystore", True), ("x.exe", True), ("out/app.AAB", True), ("internal/x/x.go", False),
                       ("internal/x/x_test.go", False), ("app/src/a.ts", False), ("mydocs/a.md", False),
                       ("internal/x/Key_Private.go", True), ("a/.ENV", True), ("X.KEY", True), ("DOCS/a.md", True)):
        check(bool(remote_grade.skip_re().search(name)) == skip, "SKIP on %s" % name)
    # A missing or empty list stops remote grading: nothing ships without it.
    real_list = os.environ["DRAFTS_LIST_REMOTE_SKIP"]
    for bad in (os.path.join(_tmp_env, "missing.txt"), os.path.join(_tmp_env, "none.env")):
        os.environ["DRAFTS_LIST_REMOTE_SKIP"] = bad
        try:
            remote_grade.skip_pattern()
            check(False, "skip_pattern took %s" % bad)
        except remote_grade.HostDown:
            check(True, "")
    os.environ["DRAFTS_LIST_REMOTE_SKIP"] = real_list

    P = remote_grade.parse
    NL, CRLF = chr(10), chr(13) + chr(10)
    N = "0123456789abcdef0123456789abcdef"
    E = "remote-grade-exit=%d " + N
    check(P(0, "ok  x" + CRLF + E % 0 + CRLF + CRLF, "", N) == (0, "ok  x"), "parse ok")
    check(P(1, "--- FAIL" + NL + E % 1 + NL, "#< CLIXML" + NL, N) == (1, "--- FAIL"), "parse fail")
    check(P(1, E % 0 + NL + "--- FAIL" + NL, "", N)[0] == remote_grade.RUNNER_FAIL, "a faked exit line before go ends counts")
    check(P(0, "ok" + NL + "remote-grade-exit=0" + NL, "", N)[0] == remote_grade.RUNNER_FAIL, "an exit line without the nonce")
    check(P(0, "ok" + NL + "remote-grade-exit=0 " + "f" * 32 + NL, "", N)[0] == remote_grade.RUNNER_FAIL, "another nonce")
    check(P(1, "remote-grade: bad flip op" + NL + E % 97 + NL, "", N)[0] == remote_grade.RUNNER_FAIL, "parse refusal")
    check(P(0, "", "", N)[0] == remote_grade.RUNNER_FAIL and P(1, "", "ParserError", N)[0] == remote_grade.RUNNER_FAIL,
          "parse no line")
    check(P(255, "", "Connection timed out", N)[0] == remote_grade.SSH_FAIL, "parse ssh down")
    check(P(0, "ok" + NL + E % 0 + NL, "warn" + NL, N) == (0, "ok" + NL + "warn"), "parse keeps stderr text")
    # A runner refusal, a lost connection or an ssh timeout is HostDown (the grade moves to the local machine), never a result.
    for code in (remote_grade.RUNNER_FAIL, remote_grade.SSH_FAIL, remote_grade.TIMEOUT):
        try:
            remote_grade.Remote._ok(code, "remote-grade: bad flip op")
            check(False, "_ok(%d) did not raise HostDown" % code)
        except remote_grade.HostDown as e:
            check("bad flip op" in str(e), "HostDown text: %s" % e)
    check(remote_grade.Remote._ok(1, "--- FAIL") == (1, "--- FAIL") and remote_grade.Remote._ok(0, "") == (0, ""), "_ok passes go codes")

    check(remote_grade.label_for("faq11240004") == "faq11240004", "plain label")
    check(re.fullmatch(r"h-l4ring-r-x-[0-9a-f]{8}", remote_grade.label_for("h-l4ring r/x")), "label sanitized")
    check(len(remote_grade.label_for("x" * 200)) == 60, "label capped")
    # Ids that sanitize or cut to the same text still get their own folders.
    labels = [remote_grade.label_for(j) for j in ("a b", "a/b", "a-b", "x" * 61, "x" * 62, "")]
    check(len(set(labels)) == len(labels) and all(re.fullmatch(r"[A-Za-z0-9._-]{1,80}", l) for l in labels),
          "labels collide or break the runner's rule: %r" % labels)

    # The command line is the fixed launcher (cmd.exe cuts at 8,191); the runner and parameters go on stdin.
    check(len(remote_grade.BOOT_CMD) < 1500, "launcher too long: %d" % len(remote_grade.BOOT_CMD))
    boot = decode(remote_grade.BOOT_CMD.rsplit(" ", 1)[1])
    check(boot == remote_grade.BOOT and "Create($p[0])" in boot and "-Nonce $p[3]" in boot
          and "-LockWait $p[6]" in boot and boot.endswith("exit $LASTEXITCODE"), "launcher")
    parts = remote_grade.payload("go", "lab1", N, ["test", "./internal/x/", "-run", "^TestF(a|b)$"],
                              {"path": "internal/x/x.go", "off": 7, "old": "<", "new": "<="}).split("\0")
    check(len(parts) == 7 and parts[1:4] == ["go", "lab1", N] and parts[6] == "0", "payload parts: %r" % parts)
    check(remote_grade.payload("go", "lab1", N, ["vet"], lock_wait="120").split("\0")[6] == "120", "payload lock wait")
    os.environ["DRAFTS_REMOTE_LOCK_WAIT"] = "42"
    try:
        check(remote_grade.payload("go", "lab1", N, ["vet"]).split("\0")[6] == "42", "payload lock wait from the env")
    finally:
        os.environ.pop("DRAFTS_REMOTE_LOCK_WAIT", None)
    check(parts[0].startswith("param(") and "\n#" not in parts[0],
          "comment lines left in the runner")
    check(all(ord(c) < 128 for c in parts[0]), "the runner must be ASCII (stdin is read in the OEM code page)")
    check(json.loads(base64.b64decode(parts[4])) == ["test", "./internal/x/", "-run", "^TestF(a|b)$"], "args")
    check(json.loads(base64.b64decode(parts[5]))["off"] == 7, "flip")
    check(remote_grade.payload("clean", "lab1", N).split("\0")[4:] == ["", "", "0"], "no args, no flip")
    for mode, label, nonce in (("go", "bad label'; x", N), ("rm", "lab1", N), ("go", "", N), ("go", "lab1", "x'; y"),
                               ("go", "lab1", "")):
        try:
            remote_grade.payload(mode, label, nonce, ["vet"])
            check(False, "payload took %r %r %r" % (mode, label, nonce))
        except ValueError:
            pass
    check("ServerAliveInterval=15" in remote_grade.SSH_OPTS, "ssh keepalives")

    # A flip's offset is in bytes: a non-ASCII character before the operator moves it.
    sent = []

    class Fake(remote_grade.Remote):
        def __init__(self):
            pass

        def go(self, args, timeout=900, flip=None):
            sent.append(flip)
            return 0, ""
    text = 'package x\n// é and 😀\nfunc f(a int) bool { return a < 3 }\n'
    off = text.index("<")
    Fake().flipped("internal\\x\\x.go", text, off, "<", "<=", ["test"])
    check(sent[0] == {"path": "internal/x/x.go", "off": len(text[:off].encode("utf-8")), "old": "<", "new": "<="},
          "flip sent: %r" % sent)
    check(text.encode("utf-8")[sent[0]["off"]:sent[0]["off"] + 1] == b"<", "byte offset points at the operator")

    # The snapshot: tracked and untracked-not-ignored files, minus SKIP, ignored files, links and folders.
    with tempfile.TemporaryDirectory() as d:
        git(d, "init", "-q")
        for rel, body in (("go.mod", "module x\n"), ("internal/x/x.go", "package x\n"), ("docs/a.md", "doc\n"),
                          ("internal/x/key_private.go", "package x\n"), (".gitignore", "ignored.txt\n"),
                          ("ignored.txt", "secret\n"), ("internal/x/new_test.go", "package x\n")):
            os.makedirs(os.path.dirname(os.path.join(d, rel)) or d, exist_ok=True)
            open(os.path.join(d, rel), "w").write(body)
        git(d, "add", "go.mod", "internal/x/x.go", "docs/a.md", ".gitignore")
        git(d, "add", "-f", "internal/x/key_private.go")
        tar = os.path.join(d, "..", os.path.basename(d) + ".tar")
        n = remote_grade.snapshot(d, tar)
        names = sorted(tarfile.open(tar).getnames())
        os.remove(tar)
        check(names == [".gitignore", "go.mod", "internal/x/new_test.go", "internal/x/x.go"], "snapshot: %r" % names)
        check(n == 4, "snapshot count")

    # Local.flipped puts the file back, also when the run raises.
    with tempfile.TemporaryDirectory() as d:
        p = os.path.join(d, "a.go")
        open(p, "w", encoding="utf-8", newline="").write("a < b\r\n")
        loc = fg.Local(d)
        seen = []
        loc.go = lambda args, timeout=900: (seen.append(open(p, encoding="utf-8", newline="").read()), (1, ""))[1]
        loc.flipped("a.go", "a < b\r\n", 2, "<", "<=", ["test"])
        check(seen == ["a <= b\r\n"], "local flip: %r" % seen)
        check(open(p, encoding="utf-8", newline="").read() == "a < b\r\n", "local flip not put back")

        def boom(args, timeout=900):
            raise RuntimeError("x")
        loc.go = boom
        try:
            loc.flipped("a.go", "a < b\r\n", 2, "<", "<=", ["test"])
        except RuntimeError:
            pass
        check(open(p, encoding="utf-8", newline="").read() == "a < b\r\n", "local flip not put back after a raise")

    check(fg.cover_parse("mod/internal/x/x.go:12:\tF\t\t75.0%\ntotal:\t(statements)\t50.0%\n") ==
          {("x.go", "F"): 75.0, ("total", "(statements)"): 50.0}, "cover_parse")

    # graded_on_host: the remote host by default; HostDown falls back to local with the reason; DRAFTS_GRADE_HOST=local skips the remote host.
    calls = []
    orig_remote, orig_run, orig_env = remote_grade.Remote, fg.run_checks, os.environ.get("DRAFTS_GRADE_HOST")

    def fake_checks(runner, *a):
        calls.append(runner.host)
        return [], {"gains": ["F 0->1"]}

    class Down:
        def __init__(self, wt, job):
            raise remote_grade.HostDown("ssh exit 255")

    class Up:
        host = "remote"

        def __init__(self, wt, job):
            pass

        def close(self):
            calls.append("closed")
    try:
        fg.run_checks = fake_checks
        os.environ.pop("DRAFTS_GRADE_HOST", None)
        remote_grade.Remote = Up
        reasons, info = fg.graded_on_host("wt", "faq1", "p", [], "re", "c")
        check(calls == ["remote", "closed"] and info["host"] == "remote" and reasons == [], "remote path: %r %r" % (calls, info))
        calls.clear()
        remote_grade.Remote = Down
        reasons, info = fg.graded_on_host("wt", "faq1", "p", [], "re", "c")
        check(calls == ["local"] and info["host"] == "local (remote: ssh exit 255)", "fallback: %r %r" % (calls, info))
        calls.clear()
        os.environ["DRAFTS_GRADE_HOST"] = "local"
        remote_grade.Remote = Up
        reasons, info = fg.graded_on_host("wt", "faq1", "p", [], "re", "c")
        check(calls == ["local"] and info["host"] == "local (DRAFTS_GRADE_HOST=local)", "forced local: %r" % info)
    finally:
        remote_grade.Remote, fg.run_checks = orig_remote, orig_run
        if orig_env is None:
            os.environ.pop("DRAFTS_GRADE_HOST", None)
        else:
            os.environ["DRAFTS_GRADE_HOST"] = orig_env

    # A HostDown in the middle of the checks (after prep) also falls back, with the checks run again locally.
    class MidDown:
        host = "remote"

        def __init__(self, wt, job):
            pass

        def close(self):
            calls.append("closed")

    def checks_mid(runner, *a):
        calls.append(runner.host)
        if runner.host == "remote":
            raise remote_grade.HostDown("remote-grade: flip text mismatch")
        return ["vet: x"], {}
    try:
        calls.clear()
        os.environ.pop("DRAFTS_GRADE_HOST", None)
        remote_grade.Remote, fg.run_checks = MidDown, checks_mid
        reasons, info = fg.graded_on_host("wt", "faq1", "p", [], "re", "c")
        check(calls == ["remote", "closed", "local"] and reasons == ["vet: x"]
              and info["host"] == "local (remote: remote-grade: flip text mismatch)", "mid fallback: %r %r" % (calls, info))

        # Any other error on the remote path (a tar error, a subprocess error) also falls back.
        class TarBoom:
            def __init__(self, wt, job):
                raise tarfile.TarError("bad tar")
        calls.clear()
        remote_grade.Remote, fg.run_checks = TarBoom, fake_checks
        reasons, info = fg.graded_on_host("wt", "faq1", "p", [], "re", "c")
        check(calls == ["local"] and info["host"] == "local (remote: bad tar)", "generic fallback: %r" % info)
        # A held job.lock propagates as Held (retry later), never a local fallback.
        class HeldBoom:
            def __init__(self, wt, job):
                raise remote_grade.Held("job-lock: held by lane=gotest")
        calls.clear()
        remote_grade.Remote, fg.run_checks = HeldBoom, fake_checks
        try:
            fg.graded_on_host("wt", "faq1", "p", [], "re", "c")
            check(False, "graded_on_host held: no Held raised")
        except remote_grade.Held:
            check(calls == [], "graded_on_host held: fell back to local: %r" % calls)
    finally:
        remote_grade.Remote, fg.run_checks = orig_remote, orig_run
        if orig_env is not None:
            os.environ["DRAFTS_GRADE_HOST"] = orig_env

    # A mutant counts as killed only when a test failed; a go error without one is not counted.
    with tempfile.TemporaryDirectory() as d:
        open(os.path.join(d, "a.go"), "w", encoding="utf-8", newline="").write("func f(a int) bool { return a < 1 && a > -1 || a == 7 }\n")
        outs = iter([(1, "--- FAIL: TestFx (0.00s)\nFAIL\nFAIL\tx\t0.1s"), (1, "go: updates to go.mod needed"),
                     (0, "ok  \tx\t0.1s"), (1, "panic: test timed out after 2m0s"), (2, "x.go:1: [build failed]")])

        class R:
            def flipped(self, *a):
                return next(outs)
        valid, killed = fg.mutation(R(), d, "p", ["a.go"], "^TestF", {"a.go": [(1, 2)]})
        check((valid, killed) == (3, 2), "mutant counting: %r" % ((valid, killed),))
    check(fg.TEST_FAILED.search("ok\nFAIL\tx 0.1s") and not fg.TEST_FAILED.search("go: FAILED to load"),
          "TEST_FAILED")

    # A junction or link inside the worktree that points outside it does not ship.
    with tempfile.TemporaryDirectory() as d, tempfile.TemporaryDirectory() as outside:
        git(d, "init", "-q")
        open(os.path.join(d, "a.go"), "w").write("package a\n")
        open(os.path.join(outside, "secret.go"), "w").write("package s\n")
        r = subprocess.run(["cmd", "/c", "mklink", "/J", os.path.join(d, "j"), outside], capture_output=True)
        if r.returncode == 0:
            tar = os.path.join(d, "..", os.path.basename(d) + "-j.tar")
            remote_grade.snapshot(d, tar)
            names = sorted(tarfile.open(tar).getnames())
            os.remove(tar)
            os.rmdir(os.path.join(d, "j"))
            check(names == ["a.go"], "junction content shipped: %r" % names)
        else:
            check(False, "could not make a junction for the test")

    src = open(fg.__file__, encoding="utf-8").read()
    check('bad = forbidden_lines(text)' in src and src.index("bad = forbidden_lines(text)") <
          src.index("more, extra = graded_on_host("), "the forbidden check must come before anything runs the file")
    check(src.index('"drafts_gate.py"), "check", wt]') < src.index("more, extra = graded_on_host("),
          "the safety gate must come before anything runs the file")


class FakeRemote:
    """Stands in for remote_grade.Remote in the fixtest unit checks: answers each go call from a list."""
    answers, calls, made = [], [], []

    def __init__(self, wt, job):
        FakeRemote.made.append((wt, job))

    def go(self, args, timeout=900, flip=None):
        FakeRemote.calls.append(args)
        a = FakeRemote.answers.pop(0)
        if isinstance(a, Exception):
            raise a
        return a

    def close(self):
        FakeRemote.calls.append("closed")


def unit_fixtest():
    """remote_grade.py fixtest: the fix-pass checks on the remote host."""
    for arg, ok in (("", False), ("a b", False), ('a"b', False), ("^Te\tst$", False),
                    ("^(TestA|TestB)$", True), (r"^TestJ\w+$", True)):
        check(remote_grade.portable(arg) == ok, "portable(%r)" % arg)
    real = remote_grade.Remote
    remote_grade.Remote = FakeRemote
    try:
        with tempfile.TemporaryDirectory() as rd:
            def run(answers, pkg="internal/x", run_re="^TestF$"):
                FakeRemote.answers, FakeRemote.calls, FakeRemote.made = list(answers), [], []
                for ext in ("vet", "named", "pkgtest"):
                    p = os.path.join(rd, "j1." + ext)
                    if os.path.exists(p):
                        os.remove(p)
                return remote_grade.fixtest("W", "j1", pkg, run_re, rd)

            def wrote():
                return [e for e in ("vet", "named", "pkgtest") if os.path.exists(os.path.join(rd, "j1." + e))]

            check(run([(0, "v"), (0, "ok n"), (0, "ok p")]) == 0, "fixtest pass")
            check(FakeRemote.calls == [["vet", "./internal/x/"], ["test", "-count=3", "-run", "^TestF$", "./internal/x/"],
                                    ["test", "-count=1", "./internal/x/"], "closed"], "fixtest steps: %r" % FakeRemote.calls)
            check(wrote() == ["vet", "named", "pkgtest"] and
                  open(os.path.join(rd, "j1.named"), encoding="utf-8").read() == "ok n\n", "fixtest files")
            check(run([(1, "vet: x")]) == 10 and wrote() == ["vet"] and FakeRemote.calls[-1] == "closed", "fixtest vet")
            check(run([(0, ""), (1, "--- FAIL: TestF")]) == 11 and wrote() == ["vet", "named"], "fixtest named")
            check(run([(0, ""), (0, ""), (1, "FAIL\tx")]) == 12 and wrote() == ["vet", "named", "pkgtest"], "fixtest pkg")
            # Exit 4 is the shared job.lock held: a Held result, closed, never a test failure.
            try:
                real._ok(4, "job-lock: held by lane=gotest")
                check(False, "_ok(4) did not raise Held")
            except remote_grade.Held:
                check(True, "")
            try:
                run([(4, "job-lock: held by lane=gotest")])
                check(False, "fixtest held: no Held")
            except remote_grade.Held:
                check(FakeRemote.calls[-1] == "closed", "fixtest held: not closed: %r" % FakeRemote.calls)
            for answers, why in (([(0, ""), (1, "FAIL x [setup failed]")], "setup"),
                                 ([remote_grade.HostDown("ssh exit 255")], "host down")):
                try:
                    run(answers)
                    check(False, "fixtest %s: no HostDown" % why)
                except remote_grade.HostDown:
                    check(FakeRemote.calls[-1] == "closed", "fixtest %s: not closed" % why)
            for pkg, run_re in (("../x", "^T$"), ("a//b", "^T$"), ("", "^T$"), ("a b", "^T$"), ("./x", "^T$"),
                                ("x/..", "^T$"), ("x", ""), ("x", 'a"b')):
                try:
                    run([], pkg=pkg, run_re=run_re)
                    check(False, "fixtest took %r %r" % (pkg, run_re))
                except remote_grade.HostDown:
                    check(FakeRemote.made == [], "fixtest shipped before refusing %r %r" % (pkg, run_re))
            # The command line: usage 2, HostDown 3, otherwise the step's code.
            out = io.StringIO()
            real_stdout, sys.stdout = sys.stdout, out
            try:
                usage = remote_grade.main(["fixtest", "W"])
                FakeRemote.answers, FakeRemote.calls = [remote_grade.HostDown("scp exit 1\nmore")], []
                down = remote_grade.main(["fixtest", "W", "j1", "internal/x", "^TestF$", rd])
                FakeRemote.answers = [ValueError("odd")]
                crash = remote_grade.main(["fixtest", "W", "j1", "internal/x", "^TestF$", rd])
                FakeRemote.answers = [(0, ""), (1, "--- FAIL")]
                named = remote_grade.main(["fixtest", "W", "j1", "internal/x", "^TestF$", rd])
                # A held job.lock is retry later: main returns 4 (never a test failure), not 3.
                FakeRemote.answers = [remote_grade.Held("job-lock: held by lane=gotest")]
                held = remote_grade.main(["fixtest", "W", "j1", "internal/x", "^TestF$", rd])
            finally:
                sys.stdout = real_stdout
            lines = out.getvalue().splitlines()
            check((usage, down, crash, named, held) == (2, 3, 3, 11, 4), "main codes: %r" % ((usage, down, crash, named, held),))
            check(lines[1] == "HOSTDOWN HostDown: scp exit 1 more" and lines[2] == "HOSTDOWN ValueError: odd" and
                  lines[3] == "remote fixtest j1: the named test does not pass over 3 runs" and
                  lines[4] == "held: remote host busy: job-lock: held by lane=gotest", "main output: %r" % lines)
    finally:
        remote_grade.Remote = real
    lib = open(os.path.join(HERE, "drafts-lib.sh.new" if os.path.exists(os.path.join(HERE, "drafts-lib.sh.new"))
                            else "drafts-lib.sh"), encoding="utf-8").read()
    body = lib[lib.index("fq_grade_fixtest() {"):]
    check(body.index('drafts_gate.py" check') < body.index('remote_grade.py" fixtest') and
          body.index("gofmt -l") < body.index('remote_grade.py" fixtest'), "fixtest: static checks must come before the remote host")
    check('verdict": *"HELD"' in lib and "then echo HELD" in lib, "fq_verdict must tell HELD from HOLD")
    queue = open(os.path.join(HERE, "drafts-queue.sh"), encoding="utf-8").read()
    check('( fq_grade_wait "$kind"' in queue and 'if [ "$v" = HELD ]; then' in queue, "drafts-queue.sh held path")
    # The ssh time limit of a go call grows by the lock wait; the other modes take no lock.
    real_run, real_conf, real_host = remote_grade.subprocess.run, remote_grade._conf, remote_grade.HOST
    seen = []

    def fake_run(cmd, **kw):
        seen.append(kw["timeout"])
        raise remote_grade.subprocess.TimeoutExpired(cmd, kw["timeout"])
    try:
        remote_grade.subprocess.run, remote_grade.HOST = fake_run, "testhost"
        for raw in ("600", "0", "", "abc", "-5", "14401", "14400"):
            remote_grade._conf = lambda name, raw=raw: raw
            remote_grade.ps("go", "t", ["vet"], timeout=100)
        remote_grade._conf = lambda name: "600"
        remote_grade.ps("prep", "t", timeout=100)
    finally:
        remote_grade.subprocess.run, remote_grade._conf, remote_grade.HOST = real_run, real_conf, real_host
    check(seen == [700, 100, 100, 100, 100, 100, 14500, 100], "ssh limit with the lock wait: %r" % seen)
    for code, _, why in remote_grade.FIX_STEPS:
        check('%d) host=remote; reasons+=("%s")' % (code, why) in body, "drafts-lib.sh reason for %d" % code)
    # Exit 4 (held job.lock): the job stays queued, never a local run, never a failure.
    check("4) host=held" in body and '"$host" = held' in body and '"verdict": "HELD"' in body and
          "return 4" in body, "drafts-lib.sh held: %r" % body[body.index("4) host=held") - 200:body.index("4) host=held") + 200])


def live_fixtest():
    """remote_grade.fixtest on the remote host: a pattern with ^ ( | ) $ reaches go intact, vet, package, setup -> HostDown."""
    with tempfile.TemporaryDirectory() as d, tempfile.TemporaryDirectory() as rd:
        git(d, "init", "-q")
        open(os.path.join(d, "go.mod"), "w").write("module y\n\ngo 1.27\n")
        os.makedirs(os.path.join(d, "p"))
        open(os.path.join(d, "p", "p.go"), "w").write("package p\n\nfunc Two() int { return 2 }\n")
        tests = ("package p\n\nimport \"testing\"\n\nfunc TestA(t *testing.T) {}\n\nfunc TestB(t *testing.T) {}\n\n"
                 "func TestC(t *testing.T) { t.Fatal(\"C ran\") }\n")
        open(os.path.join(d, "p", "p_test.go"), "w").write(tests)
        git(d, "add", "-A")
        # Only TestC fails: the named step must pass (the pattern kept C out) and run tests; the package step fails.
        rc = remote_grade.fixtest(d, "selftest-fix", "p", "^(TestA|TestB)$", rd)
        named = open(os.path.join(rd, "selftest-fix.named"), encoding="utf-8").read()
        check(rc == 12 and "no tests to run" not in named and "C ran" in
              open(os.path.join(rd, "selftest-fix.pkgtest"), encoding="utf-8").read(), "live fixtest pattern: %d %r" % (rc, named))
        open(os.path.join(d, "p", "p_test.go"), "w").write(tests.replace("t.Fatal(\"C ran\")", ""))
        check(remote_grade.fixtest(d, "selftest-fix", "p", "^(TestA|TestB)$", rd) == 0, "live fixtest pass")
        open(os.path.join(d, "p", "p.go"), "w").write("package p\n\nimport \"fmt\"\n\nfunc Two() int { fmt.Printf(\"%d\", \"s\"); return 2 }\n")
        check(remote_grade.fixtest(d, "selftest-fix", "p", "^TestA$", rd) == 10, "live fixtest vet")
        open(os.path.join(d, "p", "p.go"), "w").write("package p\n\nimport _ \"example.com/missing\"\n\nfunc Two() int { return 2 }\n")
        try:
            remote_grade.fixtest(d, "selftest-fix", "p", "^TestA$", rd)
            check(False, "live fixtest: a missing module did not raise HostDown")
        except remote_grade.HostDown as e:
            check("setup failed" in str(e) or "module" in str(e), "live fixtest setup text: %s" % e)


def live():
    """grade-go.ps1 on the remote host with a tiny module: prep, go, flip + put-back, refusals, clean."""
    with tempfile.TemporaryDirectory() as d:
        git(d, "init", "-q")
        open(os.path.join(d, "go.mod"), "w").write("module x\n\ngo 1.27\n")
        open(os.path.join(d, "x.go"), "w", encoding="utf-8", newline="").write("package x\r\n\r\n// é\r\nfunc Less(a, b int) bool { return a < b }\r\n")
        open(os.path.join(d, "x_test.go"), "w").write(
            "package x\n\nimport \"testing\"\n\nfunc TestFLess(t *testing.T) {\n\tif Less(2, 2) {\n\t\tt.Fatal(\"2<2\")\n\t}\n}\n")
        open(os.path.join(d, "env_test.go"), "w").write(
            "package x\n\nimport (\n\t\"fmt\"\n\t\"os\"\n\t\"testing\"\n)\n\nfunc TestFEnv(t *testing.T) {\n"
            "\tfmt.Printf(\"ENV %s gowork=%s cgo=%s\\n\", os.Getenv(\"HTTP_PROXY\"), "
            "os.Getenv(\"GOWORK\"), os.Getenv(\"CGO_ENABLED\"))\n}\n")
        # Test code can write the flip record next to src; the runner must refuse it, not follow it.
        open(os.path.join(d, "tamper_test.go"), "w").write(
            "//go:build tamper\n\npackage x\n\nimport (\n\t\"os\"\n\t\"testing\"\n)\n\nfunc TestFTamper(t *testing.T) {\n"
            "\tif err := os.WriteFile(\"../flip.orig\", []byte(\"pwned\"), 0o644); err != nil {\n\t\tt.Fatal(err)\n\t}\n"
            "\tif err := os.WriteFile(\"../flip.path\", []byte(\"../../escape.go\"), 0o644); err != nil {\n\t\tt.Fatal(err)\n\t}\n}\n")
        git(d, "add", "go.mod", "x.go")
        r = remote_grade.Remote(d, "selftest-remotegrade")
        try:
            rc, out = r.go(["vet", "./"])
            check(rc == 0, "live vet: %d %s" % (rc, out[-200:]))
            rc, out, text = r.cover(".")
            check(rc == 0 and "Less" in text, "live cover: %d %s | %s" % (rc, out[-200:], text[-200:]))
            body = open(os.path.join(d, "x.go"), encoding="utf-8", newline="").read()
            off = body.index("<")
            rc, out = r.flipped("x.go", body, off, "<", "<=", ["test", "./", "-count=1", "-run", "^TestFLess$"])
            check(rc != 0 and "2<2" in out, "live mutant not caught: %d %s" % (rc, out[-200:]))
            rc, out = r.go(["test", "./", "-count=1", "-run", "^TestFLess$"])
            check(rc == 0, "live flip not put back: %d %s" % (rc, out[-200:]))
            for flip, why in (({"path": "x.go", "off": len(body[:off].encode("utf-8")) + 1, "old": "<", "new": "<="}, "mismatch"),
                              ({"path": "../x.go", "off": len(body[:off].encode("utf-8")), "old": "<", "new": "<="}, "path"),
                              ({"path": "x.go", "off": len(body[:off].encode("utf-8")), "old": "<", "new": "rm"}, "op")):
                try:
                    r.go(["vet", "./"], flip=flip)
                    check(False, "live flip refusal (%s) not raised" % why)
                except remote_grade.HostDown as e:
                    check("remote-grade:" in str(e), "live refusal text (%s): %s" % (why, e))
            rc, out = r.go(["test", "./", "-count=1", "-v", "-run", "^TestFEnv$"])
            check(rc == 0 and "ENV http://127.0.0.1:9 gowork=off cgo=0" in out, "live env: %r" % out[-300:])
            rc, out = r.go(["env", "GOFLAGS", "GOTOOLCHAIN"])
            check(out.split() == ["-mod=readonly", "-buildvcs=false", "local"], "live go env: %r" % out)
            # Last: a tampered flip record ends every later call with a refusal (the grade moves to the local machine).
            rc, out = r.go(["test", "./", "-count=1", "-tags", "tamper", "-run", "^TestFTamper$"])
            check(rc == 0, "live tamper test did not run: %d %s" % (rc, out[-200:]))
            try:
                r.go(["vet", "./"])
                check(False, "live: a tampered flip record was followed")
            except remote_grade.HostDown as e:
                check("restore: bad flip record" in str(e), "live tamper refusal text: %s" % e)
        finally:
            r.close()
        rc, out = remote_grade.ps("go", r.label, ["vet", "./"])
        check(rc == remote_grade.RUNNER_FAIL and "no prepared snapshot" in out, "live clean: %d %s" % (rc, out))


def main(args):
    grader = os.path.join(HERE, "drafts_grade.py")
    if "--grader" in args:
        grader = args[args.index("--grader") + 1]
    unit(load(grader))
    unit_fixtest()
    if "--live" in args:
        live()
        live_fixtest()
    for f in fails:
        print("FAIL", f)
    print("test_remote_grade (%s): %d checks, %d failed" % (os.path.basename(grader), count[0], len(fails)))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
