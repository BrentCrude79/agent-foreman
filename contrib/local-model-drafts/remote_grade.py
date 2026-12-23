r"""Remote mode of the drafts grader: its go commands run on a remote test host (DRAFTS_REMOTE_HOST, an ssh host).

The worktree ships once per grade as a tar of its tracked and untracked-not-ignored files, with the same
exclusions as remote-gotest.sh (the list DRAFTS_LIST_REMOTE_SKIP), so gitignored secrets never leave this machine.
Each go command then runs on the remote host in that snapshot through remote-gotest/grade-go.ps1 (never a .ps1
file, never an execution-policy bypass). A mutant is sent as a byte offset and two operators, never as file text.

Every check that decides whether the model's file may run at all (the safety gate, the forbidden-call check,
gofmt, git status) stays local and runs before anything ships. HostDown means the host, ssh or the runner failed,
never the tests: the grader then grades the job locally.

Properties kept on purpose:
- an ssh timeout is HostDown, never a result;
- keepalives end a dead connection in about a minute;
- a per-call nonce on the exit line;
- clean-up when prep fails;
- SKIP ignores case;
- no file whose real path leaves the worktree ships;
- a missing skip list refuses (HostDown), so nothing ships without it.

The remote host keeps its files in %USERPROFILE%\agent-foreman-build: go (the pinned toolchain), download (the
module download cache), gopath, gomodcache, gocache, tmp, incoming and runs.
"""
import base64
import hashlib
import json
import os
import re
import secrets
import subprocess
import tarfile
import tempfile

TOOLS = os.path.dirname(os.path.abspath(__file__))
RUNNER = os.path.join(TOOLS, "remote-gotest", "grade-go.ps1")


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


HOST = _conf("DRAFTS_REMOTE_HOST")
REMOTE_DIR = "agent-foreman-build"


def skip_pattern():
    """The exclusion pattern: the regex fragments of the list DRAFTS_LIST_REMOTE_SKIP (one per line; blank and #
    lines ignored) joined with |. remote-gotest.sh builds the same pattern from the same list. A missing, unreadable
    or empty list raises HostDown: nothing ships without it. Matched without regard to case (NTFS: Key_Private.go
    and .ENV are the same files)."""
    path = _conf("DRAFTS_LIST_REMOTE_SKIP")
    try:
        with open(path, encoding="utf-8") as f:
            pats = [ln.strip() for ln in f.read().splitlines() if ln.strip() and not ln.lstrip().startswith("#")]
    except (OSError, ValueError):
        pats = []
    if not pats:
        raise HostDown("the list DRAFTS_LIST_REMOTE_SKIP is missing or empty")
    return "|".join(pats)


def skip_re():
    return re.compile(skip_pattern(), re.I)
NOISE = re.compile(r"post-quantum|store now|upgraded|CLIXML|<Objs|</Objs>")
RUNNER_FAIL = 97  # grade-go.ps1 refused or failed
HELD = 4          # the shared job.lock is held: retry later, never a test failure
SSH_FAIL = 255    # ssh could not connect
TIMEOUT = 124     # the ssh client was killed after the timeout
SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4"]
# go could not set the package up: a broken copy or module cache on the remote host, not the model's test.
SETUP_FAIL = re.compile(r"\[setup failed\]|no required module provides|missing go\.sum entry|cannot find module")


class HostDown(Exception):
    """The remote host, ssh, scp or the runner failed; the tests themselves were not judged."""


class Held(Exception):
    """The shared job.lock is held by another run (exit HELD); retry later, never a test failure."""


def label_for(job):
    """The remote folder name for a job: the id itself, or (when it had to be changed or cut) a cut id plus a hash
    of the whole id, so two jobs never share a folder."""
    s = re.sub(r"[^A-Za-z0-9._-]", "-", job)
    if s == job and 0 < len(s) <= 60:
        return s
    return (s[:51] or "job") + "-" + hashlib.sha1(job.encode("utf-8")).hexdigest()[:8]


def _b64(text):
    return base64.b64encode(text.encode("utf-8")).decode("ascii")


def runner_text():
    """grade-go.ps1 without its comment lines."""
    lines = open(RUNNER, encoding="utf-8").read().replace("\r", "").split("\n")
    return "\n".join(l for l in lines if l.strip() and not l.lstrip().startswith("#"))


# The remote ssh runs commands through cmd.exe, which cuts a command line at 8,191 characters, and the runner alone
# encodes to about 12,000. So the encoded command is this fixed launcher, and the runner text and its
# parameters come on stdin, NUL-separated. Still inline: no .ps1 file, no execution-policy bypass.
BOOT = ("$t=[Console]::In.ReadToEnd();$p=$t.Split([char]0);"
        "& ([scriptblock]::Create($p[0])) -Mode $p[1] -Label $p[2] -Nonce $p[3] -ArgsB64 $p[4] -FlipB64 $p[5]"
        " -LockWait $p[6]; exit $LASTEXITCODE")
BOOT_CMD = "powershell -NoProfile -NonInteractive -EncodedCommand " + \
    base64.b64encode(BOOT.encode("utf-16-le")).decode("ascii")


def payload(mode, label, nonce, args=None, flip=None, lock_wait=None):
    """stdin for BOOT: the runner, then its parameters (args and flip as base64 JSON, then the lock wait),
    NUL-separated. The wait comes from DRAFTS_REMOTE_LOCK_WAIT unless given; grade-go.ps1's Get-LockWait
    falls back to 0 for anything else."""
    if mode not in ("prep", "go", "clean") or not re.fullmatch(r"[A-Za-z0-9._-]{1,80}", label) \
            or not re.fullmatch(r"[0-9a-f]{16,64}", nonce):
        raise ValueError("bad mode, label or nonce")
    if lock_wait is None:
        lock_wait = _conf("DRAFTS_REMOTE_LOCK_WAIT") or "0"
    return "\0".join([runner_text(), mode, label, nonce,
                      _b64(json.dumps(args)) if args is not None else "",
                      _b64(json.dumps(flip)) if flip is not None else "",
                      str(lock_wait)])


def lock_wait_seconds():
    """DRAFTS_REMOTE_LOCK_WAIT as the runner reads it (Get-LockWait): 0 for anything but a whole number 0-14400."""
    raw = _conf("DRAFTS_REMOTE_LOCK_WAIT") or "0"
    return int(raw) if re.fullmatch(r"[0-9]{1,9}", raw) and int(raw) <= 14400 else 0


def ps(mode, label, args=None, flip=None, timeout=900):
    if not HOST:
        raise HostDown("no remote test host configured")
    nonce = secrets.token_hex(16)
    if mode == "go":  # waiting for the lock is not go's time: without this a long wait reads as a go timeout
        timeout += lock_wait_seconds()
    cmd = ["ssh", "-q"] + SSH_OPTS + [HOST, BOOT_CMD]
    try:
        r = subprocess.run(cmd, input=payload(mode, label, nonce, args, flip), capture_output=True,
                           text=True, encoding="utf-8", errors="replace", timeout=timeout)
    except subprocess.TimeoutExpired:
        return TIMEOUT, "remote-grade: ssh timeout after %d s" % timeout
    return parse(r.returncode, r.stdout, r.stderr, nonce)


def _lines(text):
    lines = [l for l in text.replace("\r", "").split("\n") if not NOISE.search(l)]
    while lines and not lines[-1].strip():
        lines.pop()
    return lines


def parse(ssh_rc, stdout, stderr, nonce):
    """(code, output) from one runner call. The code is the runner's last stdout line,
    "remote-grade-exit=<n> <nonce>" (go's own output reaches stdout through 2>&1; stderr holds only PowerShell's
    and ssh's). Test output cannot fake it: the nonce is new for every call and the runner prints the line after
    go returns. ssh failing to connect is SSH_FAIL; a call that ends without the line (killed, a PowerShell
    error) is RUNNER_FAIL, so it is never read as a test result."""
    out, err = _lines(stdout), _lines(stderr)
    if ssh_rc == SSH_FAIL:
        return SSH_FAIL, "\n".join((out + err)[-5:]) or "ssh exit 255"
    m = re.fullmatch(r"remote-grade-exit=(-?\d+) " + re.escape(nonce), out[-1].strip()) if out else None
    if not m:
        return RUNNER_FAIL, "remote-grade: no exit line (ssh exit %d) %s" % (ssh_rc, " | ".join((out + err)[-3:])[-200:])
    return int(m.group(1)), "\n".join(out[:-1] + err)


def snapshot(wt, tar_path):
    """Tar of the worktree's tracked and untracked-not-ignored files minus SKIP; returns the file count. A link,
    a junction or a file whose real path leaves the worktree is left out."""
    r = subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-C", wt, "ls-files",
                        "-co", "--exclude-standard", "-z"], capture_output=True)
    if r.returncode != 0:
        raise HostDown("git ls-files failed")
    skip = skip_re()
    top = os.path.normcase(os.path.realpath(wt)) + os.sep
    n = 0
    with tarfile.open(tar_path, "w", format=tarfile.PAX_FORMAT) as tf:
        for raw in r.stdout.split(b"\0"):
            name = raw.decode("utf-8", "surrogateescape")
            if not name or skip.search(name):
                continue
            path = os.path.join(wt, name)
            if os.path.islink(path) or not os.path.isfile(path):
                continue
            if not os.path.normcase(os.path.realpath(path)).startswith(top):
                continue
            tf.add(path, arcname=name, recursive=False)
            n += 1
    if n == 0:
        raise HostDown("empty snapshot")
    return n


class Remote:
    host = "remote"

    def __init__(self, wt, job):
        if not HOST:
            raise HostDown("no remote test host configured")
        self.wt, self.label = wt, label_for(job)
        fd, tar = tempfile.mkstemp(suffix=".tar")
        os.close(fd)
        try:
            snapshot(wt, tar)
            try:
                r = subprocess.run(["scp", "-q"] + SSH_OPTS + [tar, "%s:%s/incoming/src-grade-%s.tar" %
                                                               (HOST, REMOTE_DIR, self.label)],
                                   capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=600)
            except subprocess.TimeoutExpired:
                raise HostDown("scp timeout")
            if r.returncode != 0:
                raise HostDown("scp exit %d %s" % (r.returncode, (r.stdout + r.stderr).strip()[-120:]))
            self._ok(*ps("prep", self.label, timeout=600))
        except BaseException:
            self.close()  # a part-copied tar or half-extracted folder on the remote host
            raise
        finally:
            os.remove(tar)

    @staticmethod
    def _ok(rc, out):
        if rc == HELD:
            raise Held(out.strip()[-160:] or "exit %d" % rc)
        if rc in (SSH_FAIL, RUNNER_FAIL, TIMEOUT):
            raise HostDown(out.strip()[-160:] or "exit %d" % rc)
        return rc, out

    def go(self, args, timeout=900, flip=None):
        return self._ok(*ps("go", self.label, args, flip, timeout=timeout))

    def cover(self, pkg):
        rc, out = self.go(["test", "-count=1", "-timeout", "300s", "-coverprofile={RUN}/cover.out", "./" + pkg + "/"])
        if rc != 0 and SETUP_FAIL.search(out):
            raise HostDown("go setup failed on the remote host: " + out.strip().splitlines()[-1][:120])
        text = self.go(["tool", "cover", "-func={RUN}/cover.out"])[1] if rc == 0 else ""
        return rc, out, text

    def flipped(self, rel, text, off, op, new, args):
        flip = {"path": rel.replace("\\", "/"), "off": len(text[:off].encode("utf-8")), "old": op, "new": new}
        return self.go(args, flip=flip)

    def close(self):
        try:
            ps("clean", self.label, timeout=120)
        except Exception:  # a periodic clean-up of the remote folder clears what is left
            pass


# fixtest checks. drafts-lib.sh's fq_grade_fixtest runs its static checks (git status, the safety gate, gofmt)
# locally first, then calls "remote_grade.py fixtest"; any exit code other than these three or 0 makes it run the
# same steps locally.
FIX_STEPS = ((10, "vet", "vet"),
             (11, "named", "the named test does not pass over 3 runs"),
             (12, "pkgtest", "the package's tests fail"))


def portable(arg):
    """PowerShell 5.1 drops an empty argument and does not escape a quote when it starts go, so a pattern with
    either (or white space) would reach go changed. Such a job is checked locally instead."""
    return bool(arg) and not re.search(r'[\s"]', arg)


def fixtest(wt, job, pkg, run_re, rd):
    """fq_grade_fixtest's three go steps on the remote host, each writing the file the local path writes (<job>.vet,
    .named, .pkgtest). Returns 0, or the first failing step's code (10, 11, 12); raises HostDown when the host could
    not judge the fix (setup failures included: the local run then decides)."""
    if not portable(run_re) or not re.fullmatch(r"[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*", pkg) \
            or any(s.strip(".") == "" for s in pkg.split("/")):
        raise HostDown("pattern or package not portable to the remote host")
    pp = "./" + pkg + "/"
    args = {"vet": ["vet", pp], "named": ["test", "-count=3", "-run", run_re, pp], "pkgtest": ["test", "-count=1", pp]}
    remote = Remote(wt, job)
    try:
        for code, ext, _ in FIX_STEPS:
            rc, out = remote.go(args[ext], timeout=1500)
            if rc == HELD:
                raise Held(out.strip()[-160:] or "job-lock held")
            if rc != 0 and SETUP_FAIL.search(out):
                raise HostDown("go setup failed on the remote host: " + out.strip().splitlines()[-1][:120])
            with open(os.path.join(rd, "%s.%s" % (job, ext)), "w", encoding="utf-8", newline="\n") as f:
                f.write(out + "\n" if out else "")
            if rc != 0:
                return code
        return 0
    finally:
        remote.close()


def main(argv):
    if len(argv) != 6 or argv[0] != "fixtest":
        print("usage: remote_grade.py fixtest WORKTREE JOB PKG RUN_RE RUNDIR")
        return 2
    wt, job, pkg, run_re, rd = argv[1:]
    try:
        code = fixtest(wt, job, pkg, run_re, rd)
    except Held as e:  # the shared job.lock is held: retry later, never a test failure
        print("held: remote host busy: %s" % " ".join(str(e).split())[:200])
        return HELD
    except Exception as e:  # HostDown or anything else: the caller checks locally
        print("HOSTDOWN %s: %s" % (type(e).__name__, " ".join(str(e).split())[:200]))
        return 3
    print("remote fixtest %s: %s" % (job, dict((c, w) for c, _, w in FIX_STEPS).get(code, "pass")))
    return code


if __name__ == "__main__":
    import sys
    sys.exit(main(sys.argv[1:]))
