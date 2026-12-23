r"""Put one job in the standing queue. No model involved.

Usage (always with python -I):
  python -I drafts_enqueue.py --prio 1|2|3 [--open] --kind hunt|cover|testgap|fixtest|logtriage --id ID
      --brief NAME.md --base HEX --turns N --pkg internal/x [--other HEX|-] [--tags T|-] [--files F ...] [--re RE]
  python -I drafts_enqueue.py --prio 1|2|3 [--open] --kind hunt|logtriage --id ID --brief NAME.md --base HEX --turns N
      --targets FILE [--fanout on|areas|off] [--other HEX|-] [--tags T|-]      (fan-out: one request, many jobs)

Job file: <queue>/pending/<prio>-<open>-<yyyymmddHHMMSS>-<id>.job, one line of ten space-separated fields:
  id kind brief base turns pkg other tags files re        ("-" for a field the kind does not use)
  plus an 11th field, the repository key, only for a job in a repository other than the first one in DRAFTS_REPOS.
open: 0 = open-area job (sorts first inside its priority class), 1 = not.
Settings (drafts.env, or the environment): DRAFTS_HOME, DRAFTS_ROOT (queue root, default <home>/queue),
DRAFTS_BRIEFS (brief folder, default <home>/briefs), DRAFTS_REPOS, DRAFTS_PKG_ROOTS, DRAFTS_GATE_REPO, DRAFTS_FANOUT.
Exit 0 = written (prints the path), 2 = refused (prints why), 4 = a fan-out failed half way and something is left
behind (the message lists which jobs are queued and which files could not be removed).
An id ending in -rpt is for the runner's report-only continuations: it is refused unless --continuation is given (the
runner passes it; it names a single job, never together with --targets).

Fan-out (--targets FILE, hunt and logtriage only, not together with --pkg): FILE is UTF-8 text, one target per line as
<package path><TAB><one-line target>; blank lines and lines starting with # are ignored; 1 to 50 targets; each package is
checked by the rules of --pkg; a control character, a duplicate, or a target of more than 300 characters is refused with
its line number. DRAFTS_FANOUT (or --fanout) chooses the shape, per lane (DRAFTS_FANOUT_<AGENT> for a job pinned to
that agent, see DRAFTS_AGENTS, wins over DRAFTS_FANOUT):
  on     one job per target (default; for local models)
  areas  targets of one area (the first two components of the package path) share one job
  off    one job holding every target
The jobs are <id>-t01, <id>-t02, ... each with its own brief <id>-tNN.md (the original brief, then the target).
Order: everything is checked first; the group is reserved with an exclusive create of <home>/groups/<id>.json.new (a second
enqueue of the same id is refused); the briefs and the final group file <home>/groups/<id>.json are in place before any
job file is visible; the job files are written under hidden names and then renamed into pending/ one after another, so
the jobs become visible one after another, not all at once. A failure (or Ctrl-C) rolls back: a job already in pending/ is
renamed back to a hidden name first; one that cannot be (a runner has claimed it) stays, with its brief and the group
file, and the message says so (exit 4). A leftover .json.new older than 10 minutes with no job of that id anywhere is taken
over together with its briefs. A queue folder that cannot be listed refuses the request.
"""
import argparse
import datetime
import errno
import json
import os
import re
import secrets
import sys
import time
import unicodedata


def _conf(key, default=""):
    """A setting: the environment first, then drafts.env (the file named by DRAFTS_ENV, else the one beside this
    script). Lines are KEY=VALUE or KEY="VALUE"; $HOME and ~ expand."""
    if key in os.environ:
        return os.environ[key]
    path = os.environ.get("DRAFTS_ENV") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "drafts.env")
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


HOME_DIR = _conf("DRAFTS_HOME") or os.path.join(os.path.expanduser("~"), ".agent-foreman", "drafts")
ROOT = _conf("DRAFTS_ROOT") or os.path.join(HOME_DIR, "queue")
BRIEFS = _conf("DRAFTS_BRIEFS") or os.path.join(HOME_DIR, "briefs")
GROUPS = os.path.join(HOME_DIR, "groups")
# the repository table: "key=path" pairs separated by spaces; the first key is the default repository
REPO_TABLE = [p.split("=", 1) for p in _conf("DRAFTS_REPOS").split() if "=" in p]
REPOS = tuple(k for k, _ in REPO_TABLE)
DEFAULT_REPO = REPOS[0] if REPOS else ""
PKG_ROOTS = _conf("DRAFTS_PKG_ROOTS", "internal|cmd")
# It becomes part of PKG_RE, so it must be plain folder names: refused otherwise.
if not re.fullmatch(r"[A-Za-z0-9_-]+(\|[A-Za-z0-9_-]+)*", PKG_ROOTS):
    sys.exit("DRAFTS_PKG_ROOTS must be folder names separated by | (letters, digits, _ and -): %r" % PKG_ROOTS)
KINDS = ("hunt", "cover", "testgap", "fixtest", "logtriage")
ID_RE = re.compile(r"^[a-z0-9-]+$")
COVER_ID_RE = re.compile(r"^fa[a-z0-9]+[0-9]{2}$")  # drafts_grade.py derives tag and test-file name from the id
HEX_RE = re.compile(r"^[0-9a-f]{7,40}$")
BRIEF_RE = re.compile(r"^[A-Za-z0-9._-]+\.md$")
PKG_RE = re.compile(r"^(%s)/[A-Za-z0-9._/-]+$" % PKG_ROOTS)
TAGS_RE = re.compile(r"^[A-Za-z0-9_]+(,[A-Za-z0-9_]+)*$")
FILE_RE = re.compile(r"^[A-Za-z0-9._/-]+$")
RE_RE = re.compile(r"^[A-Za-z0-9_^$|()./*+?-]+$")
FANOUT_MODES = ("on", "areas", "off")
MAX_TARGETS = 50
MAX_TARGET_CHARS = 300
MAX_TARGETS_BYTES = 1 << 20
MAX_PKG_CHARS = 200
MAX_ID = 60
QUEUE_FOLDERS = ("pending", "running", "done", "held")
STALE_NEW_SECONDS = 600  # a leftover groups/<id>.json.new older than this may be taken over


class Refuse(Exception):
    """A check failed before anything was written (or after a reservation that the caller releases)."""


def fail(msg, code=2):
    print("refused: " + msg)
    sys.exit(code)


def rnd():
    return secrets.token_hex(4)


def excl_open(path):
    """Create path for writing, exclusively (O_EXCL: refuses when anything, a link included, is already there)."""
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_BINARY", 0)
    return os.fdopen(os.open(path, flags, 0o644), "wb")


def try_remove(path, failed=None):
    """Remove a file; a failure is recorded in `failed` (a list) when one is given."""
    try:
        os.remove(path)
    except FileNotFoundError:
        pass
    except OSError as e:
        if failed is not None:
            failed.append("%s (%s)" % (path, e.strerror or type(e).__name__))


def fsync_dir(path):
    """Best effort (not available on Windows): make the renames in a folder durable."""
    try:
        fd = os.open(path, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass


def place_new(tmp, final):
    """Put tmp at final, never replacing a file that is already there; tmp is gone afterwards."""
    try:
        os.link(tmp, final)
    except FileExistsError:
        raise
    except OSError:  # no hard links on this file system: check, then rename
        if os.path.lexists(final):
            raise FileExistsError(errno.EEXIST, "File exists", final)
        os.rename(tmp, final)
        return
    try_remove(tmp)


def safe_path(p):
    return ".." not in p.split("/") and not p.startswith("/") and "//" not in p and not p.endswith("/")


def pkg_ok(repo, pkg):
    """The package rule, for --pkg and for every line of a targets file: a path under one of the package roots (no ..,
    no trailing slash); another repository may give "-" (no package)."""
    if repo != DEFAULT_REPO and pkg == "-":
        return True
    return bool(PKG_RE.fullmatch(pkg)) and safe_path(pkg)


def add_gate_note(brief_path, base):
    """A draft brief that names a .go file the safety gate already refuses at the job's base gets the standing
    "Files you cannot edit" paragraph listing those files, so the model leaves them to a human or another writer
    instead of spending turns on them. A failure here never blocks the job."""
    try:
        sys.dont_write_bytecode = True
        sys.path.append(os.path.dirname(os.path.abspath(__file__)))
        import gate_blocked_files
        with open(brief_path, encoding="utf-8") as f:
            text = f.read()
        note = gate_blocked_files.note_for_brief(_conf("DRAFTS_GATE_REPO") or dict(REPO_TABLE).get(DEFAULT_REPO, ""), base, text)
        if not note:
            return
        tmp = "%s.gatenote.%s.tmp" % (brief_path, rnd())
        try:
            with open(tmp, "x", encoding="utf-8", newline="\n") as f:
                f.write(text.rstrip("\n") + "\n\n" + note)
            os.replace(tmp, brief_path)
        except BaseException:
            try_remove(tmp)
            raise
        print("gate note: %d named files the gate refuses" % note.count("\n- "))
    except Exception as e:  # the note is a help, not a gate
        print("gate note skipped: %s" % type(e).__name__)


def list_folder(d):
    """The names in a queue folder; one that cannot be listed refuses the request (it is not read as empty)."""
    try:
        return os.listdir(os.path.join(ROOT, d))
    except OSError as e:
        raise Refuse("cannot list the queue folder %s: %s" % (d, e.strerror or type(e).__name__))


def job_where(jid, folders):
    """The first of the queue folders holding a job file for this id, or ""."""
    suffix = "-" + jid + ".job"
    for d in folders:
        for n in list_folder(d):
            if n.endswith(suffix) and n.split("-", 3)[-1] == jid + ".job":
                return d
    return ""


# ---------- fan-out ----------

def read_targets(path, repo):
    """The targets file as a list of {"line", "package", "target"}. Any problem refuses the whole request, naming the
    line. The file is text: nothing in it is ever executed or used as a path."""
    try:
        with open(path, "rb") as f:
            raw = f.read(MAX_TARGETS_BYTES + 1)
    except OSError as e:
        fail("cannot read the targets file: %s" % e.strerror)
    if len(raw) > MAX_TARGETS_BYTES:
        fail("the targets file is larger than %d bytes" % MAX_TARGETS_BYTES)
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        fail("the targets file is not UTF-8 text")
    targets, seen = [], {}
    for n, line in enumerate(text.split("\n"), 1):
        if line.endswith("\r"):
            line = line[:-1]
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        pkg, tab, target = line.partition("\t")
        if not tab:
            fail("targets file line %d: expected <package path><TAB><target>" % n)
        for part in (pkg, target):
            for ch in part:
                if unicodedata.category(ch) in ("Cc", "Zl", "Zp"):
                    fail("targets file line %d: a control character (U+%04X) is not allowed" % (n, ord(ch)))
        pkg, target = pkg.strip(), target.strip()
        if not target:
            fail("targets file line %d: the target is empty" % n)
        if len(target) > MAX_TARGET_CHARS:
            fail("targets file line %d: the target is %d characters (max %d)" % (n, len(target), MAX_TARGET_CHARS))
        if len(pkg) > MAX_PKG_CHARS:
            fail("targets file line %d: the package is %d characters (max %d)" % (n, len(pkg), MAX_PKG_CHARS))
        if not pkg_ok(repo, pkg):
            fail("targets file line %d: the package must be a path under one of %s (no .., no trailing slash)"
                 % (n, PKG_ROOTS.replace("|", ", ")))
        if (pkg, target) in seen:
            fail("targets file line %d: the same package and target as line %d" % (n, seen[(pkg, target)]))
        seen[(pkg, target)] = n
        if len(targets) >= MAX_TARGETS:
            fail("targets file line %d: more than %d targets" % (n, MAX_TARGETS))
        targets.append({"line": n, "package": pkg, "target": target})
    if not targets:
        fail("the targets file holds no target")
    return targets


def lane_agent(job_id):
    """The agent a job id is pinned to: the first agent in DRAFTS_AGENTS whose -<agent>- appears in the id (the runner's
    rule), or ""."""
    for ag in _conf("DRAFTS_AGENTS").split():
        if "-%s-" % ag in job_id:
            return ag
    return ""


def fanout_mode(cli, first_job_id):
    """--fanout, else the lane's DRAFTS_FANOUT_<AGENT>, else DRAFTS_FANOUT, else on."""
    mode = cli or ""
    if not mode:
        ag = lane_agent(first_job_id)
        if ag:
            mode = _conf("DRAFTS_FANOUT_" + re.sub(r"[^A-Za-z0-9]", "_", ag).upper())
        mode = mode or _conf("DRAFTS_FANOUT") or "on"
    mode = mode.strip().lower()
    if mode not in FANOUT_MODES:
        fail("DRAFTS_FANOUT must be one of %s (got %r)" % (", ".join(FANOUT_MODES), mode))
    return mode


def area_of(pkg):
    """The area of a package path: its first two components."""
    return "/".join(pkg.split("/")[:2])


def plan_jobs(mode, targets):
    """The targets of each job, in order: on = one each, off = all in one, areas = one job per area (in order of first
    appearance)."""
    if mode == "on":
        return [[t] for t in targets]
    if mode == "off":
        return [list(targets)]
    order, by_area = [], {}
    for t in targets:
        k = area_of(t["package"])
        if k not in by_area:
            by_area[k] = []
            order.append(k)
        by_area[k].append(t)
    return [by_area[k] for k in order]


def job_pkg(mode, items):
    """The package field of a job: the one package all its targets share, else the area (areas), else the first."""
    pkgs = [t["package"] for t in items]
    if len(set(pkgs)) == 1:
        return pkgs[0]
    return area_of(pkgs[0]) if mode == "areas" else pkgs[0]


def job_brief(original, items, mode):
    """The original brief (bytes, unchanged) then the job's target section."""
    out = original if original.endswith(b"\n") else original + b"\n"
    if len(items) == 1 and mode != "off":
        t = items[0]
        text = ("\n## Your one target (added by the enqueuer)\n\nPackage: %s\nTarget: %s\n\n"
                "Cover only this target. Other jobs cover the others.\n" % (t["package"], t["target"]))
    else:
        lines = ["", "## Your targets (added by the enqueuer)", ""]
        lines += ["- Package: %s, target: %s" % (t["package"], t["target"]) for t in items]
        lines += ["", "Cover only these targets. Other jobs cover the others." if mode == "areas"
                  else "Cover all of these targets. No other job covers them.", ""]
        text = "\n".join(lines)
    return out + text.encode("utf-8")


def put(made, path, data):
    """Write a file through a hidden tmp (created exclusively, random name) and place it without replacing anything; the
    path is recorded in `made` once it is in place."""
    d, n = os.path.split(path)
    tmp = os.path.join(d, ".%s.%s.tmp" % (n, rnd()))
    try:
        with excl_open(tmp) as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        place_new(tmp, path)
    except BaseException:
        try_remove(tmp)
        raise
    made.append(path)


def take_over_stale(gid, new_path):
    """A groups/<gid>.json.new left by an enqueue that died: taken over (with the briefs <gid>-tNN.md) only when it is older
    than STALE_NEW_SECONDS and no job of that id is in any queue folder. True = the reservation is gone, try again."""
    try:
        age = time.time() - os.stat(new_path).st_mtime
    except FileNotFoundError:
        return True
    except OSError:
        return False
    if age < STALE_NEW_SECONDS:
        return False
    pat = re.compile(r"[123]-[01]-[0-9]{14}-" + re.escape(gid) + r"-t[0-9]{2}\.job")
    for d in QUEUE_FOLDERS:
        if any(pat.fullmatch(n) for n in list_folder(d)):
            return False
    aside = "%s.gone.%s" % (new_path, rnd())
    try:
        os.rename(new_path, aside)  # one rename wins; a loser sees the file gone
    except OSError:
        return False
    try_remove(aside)
    bpat = re.compile(r"\.?" + re.escape(gid) + r"-t[0-9]{2}\.md(\.[0-9a-f]+\.tmp)?")
    try:
        names = os.listdir(BRIEFS)
    except OSError:
        return False
    failed = []
    for n in names:
        if bpat.fullmatch(n):
            try_remove(os.path.join(BRIEFS, n), failed)
    return not failed


def reserve_group(gid, group_path):
    """Reserve the group: an exclusive create of groups/<gid>.json.new. Returns (open file, its path); refuses when the
    group exists or another enqueue holds the reservation."""
    try:
        os.makedirs(GROUPS, exist_ok=True)
    except OSError as e:
        raise Refuse("cannot make %s: %s" % (GROUPS, e.strerror or type(e).__name__))
    new_path = group_path + ".new"
    for attempt in (1, 2):
        if os.path.lexists(group_path):
            raise Refuse("a group with id %s already exists (%s)" % (gid, group_path))
        try:
            f = excl_open(new_path)
        except FileExistsError:
            if attempt == 2 or not take_over_stale(gid, new_path):
                raise Refuse("a group with id %s is already being written (%s exists; one older than %d minutes with no "
                             "job of that id is taken over)" % (gid, new_path, STALE_NEW_SECONDS // 60))
            continue
        except OSError as e:
            raise Refuse("cannot reserve the group %s: %s" % (gid, e.strerror or type(e).__name__))
        if os.path.lexists(group_path):  # finished by another enqueue between the check and the reserve
            f.close()
            try_remove(new_path)
            raise Refuse("a group with id %s already exists (%s)" % (gid, group_path))
        return f, new_path
    raise Refuse("a group with id %s is already being written (%s)" % (gid, new_path))


def plan_checked(a, targets, mode):
    """The jobs of the request, each checked: no job of that id in any queue folder, no brief of that name."""
    jobs = []
    for i, items in enumerate(plan_jobs(mode, targets), 1):
        jid = "%s-t%02d" % (a.id, i)
        where = job_where(jid, QUEUE_FOLDERS)
        if where:
            raise Refuse("a job with id %s is already in %s" % (jid, where))
        bname = jid + ".md"
        if os.path.lexists(os.path.join(BRIEFS, bname)):
            raise Refuse("brief %s already exists in %s" % (bname, BRIEFS))
        jobs.append({"id": jid, "brief": bname, "items": items, "pkg": job_pkg(mode, items)})
    return jobs


def fan_out(a, files):
    """One request, many jobs (see the module docstring for the order and the rollback). Exits 0 when written, 2 when
    refused, 4 when a failure left something behind."""
    if len(a.id) + 4 > MAX_ID:
        fail("id must be at most %d characters for a fan-out (each job gets -tNN)" % (MAX_ID - 4))
    targets = read_targets(a.targets, a.repo)
    mode = fanout_mode(a.fanout, a.id + "-t01")
    original_path = os.path.join(BRIEFS, a.brief)
    try:
        with open(original_path, "rb") as f:
            original = f.read()
    except OSError:
        fail("brief %s cannot be read in %s" % (a.brief, BRIEFS))
    if not original.strip():
        fail("brief %s is empty: a job without its task is never queued" % a.brief)
    group_path = os.path.join(GROUPS, a.id + ".json")
    grp = new_path = None
    try:
        grp, new_path = reserve_group(a.id, group_path)
        jobs = plan_checked(a, targets, mode)
    except Refuse as e:
        if grp is not None:
            grp.close()
            try_remove(new_path)
        fail(str(e))
    group = {
        "version": 1, "id": a.id, "kind": a.kind, "base": a.base, "fanout": mode,
        "targets": [{"line": t["line"], "package": t["package"], "target": t["target"], "job": j["id"]}
                    for j in jobs for t in j["items"]],
    }
    group["targets"].sort(key=lambda t: t["line"])
    stamp = datetime.datetime.now().strftime("%Y%m%d%H%M%S")
    made, pending_tmp, placed = [], [], []  # placed: (final path, job id)
    try:
        for j in jobs:  # the briefs
            put(made, os.path.join(BRIEFS, j["brief"]), job_brief(original, j["items"], mode))
        if a.kind == "logtriage" and a.repo == DEFAULT_REPO:
            for j in jobs:
                add_gate_note(os.path.join(BRIEFS, j["brief"]), a.base)
        fsync_dir(BRIEFS)
        # The group file: written into the reservation, then renamed to its final name. It is in place before any job file
        # is visible.
        grp.write((json.dumps(group, indent=1) + "\n").encode("ascii"))
        grp.flush()
        os.fsync(grp.fileno())
        grp.close()
        made.append(group_path)
        os.replace(new_path, group_path)
        new_path = None
        fsync_dir(GROUPS)
        # Every job file is written under a hidden name first (not *.job, so the runner never sees it half-written); the
        # renames into pending/ come last, one after another.
        for j in jobs:
            name = "%s-%d-%s-%s.job" % (a.prio, 0 if a.open else 1, stamp, j["id"])
            fields = [j["id"], a.kind, j["brief"], a.base, a.turns, j["pkg"], a.other, a.tags, files, a.regex]
            if a.repo != DEFAULT_REPO:
                fields.append(a.repo)
            final = os.path.join(ROOT, "pending", name)
            tmp = os.path.join(ROOT, "pending", ".%s.%s.tmp" % (name, rnd()))
            pending_tmp.append((tmp, final, j["id"]))
            with excl_open(tmp) as f:
                f.write((" ".join(fields) + "\n").encode("utf-8"))
                f.flush()
                os.fsync(f.fileno())
        fsync_dir(os.path.join(ROOT, "pending"))
        for tmp, final, jid in pending_tmp:
            os.replace(tmp, final)
            placed.append((final, jid))
    except BaseException as e:  # Exception, and Ctrl-C and the like
        why = ("interrupted" if isinstance(e, KeyboardInterrupt)
               else e.strerror if isinstance(e, OSError) and e.strerror else type(e).__name__)
        failed, queued = [], []
        try:
            grp.close()
        except Exception:
            pass
        if new_path:
            try_remove(new_path, failed)
        done_finals = set(f for f, _ in placed)
        for tmp, final, jid in pending_tmp:
            # a job renamed into pending/ whose bookkeeping did not run (the failure came right after the rename) counts
            if final not in done_finals and os.path.lexists(final) and not os.path.lexists(tmp):
                placed.append((final, jid))
                done_finals.add(final)
            elif final not in done_finals:
                try_remove(tmp, failed)
        for final, jid in placed:
            # back to a hidden name first: if that fails a runner has claimed the job (or it cannot be moved), so it stays
            hidden = os.path.join(os.path.dirname(final), ".%s.%s.undo" % (os.path.basename(final), rnd()))
            try:
                os.rename(final, hidden)
            except OSError:
                queued.append(jid)
                continue
            try_remove(hidden, failed)
        keep = set(j["brief"] for j in jobs if j["id"] in queued)
        for p in made:
            if queued and p == group_path:
                continue
            if os.path.dirname(p) == BRIEFS and os.path.basename(p) in keep:
                continue
            try_remove(p, failed)
        msg = "could not write the fan-out (%s)" % why
        if queued:
            msg += ("; these jobs are queued and could not be taken back (a runner has claimed them, or they could not be "
                    "moved): %s; their briefs and the group file %s were kept" % (", ".join(queued), group_path))
        else:
            msg += "; nothing was queued"
        if failed:
            msg += "; these files could not be removed: %s" % "; ".join(failed)
        fail(msg, 4 if queued or failed else 2)
    try:
        for final, _ in placed:
            print(final)
        print("group %s: %d targets in %d jobs (fanout %s): %s" % (a.id, len(targets), len(jobs), mode, group_path))
    except OSError:
        pass  # a closed pipe: the group is queued all the same


def main():
    ap = argparse.ArgumentParser(prog="drafts_enqueue.py")
    ap.add_argument("--prio", required=True)
    ap.add_argument("--open", action="store_true")
    ap.add_argument("--kind", required=True)
    ap.add_argument("--id", required=True)
    ap.add_argument("--brief", required=True)
    ap.add_argument("--base", required=True)
    ap.add_argument("--turns", required=True)
    ap.add_argument("--pkg", default=None)
    ap.add_argument("--other", default="-")
    ap.add_argument("--tags", default="-")
    ap.add_argument("--files", nargs="+", default=None)
    ap.add_argument("--re", dest="regex", default="-")
    ap.add_argument("--repo", default=DEFAULT_REPO)  # a key in DRAFTS_REPOS that the runner maps to a repository
    ap.add_argument("--targets", default=None)  # fan-out: a file of <package><TAB><target> lines
    ap.add_argument("--fanout", default=None)  # on|areas|off, overriding DRAFTS_FANOUT for this request
    ap.add_argument("--continuation", action="store_true")  # the runner's report-only continuation: the one id ending in -rpt
    try:
        a = ap.parse_args()
    except SystemExit:
        sys.exit(2)

    if a.prio not in ("1", "2", "3"):
        fail("prio must be 1, 2 or 3")
    if a.kind not in KINDS:
        fail("kind must be one of " + ", ".join(KINDS))
    if not ID_RE.fullmatch(a.id) or len(a.id) > MAX_ID:
        fail("id must match [a-z0-9-]+ (max 60)")
    if a.id.endswith("-rpt") and not a.continuation:
        fail("an id ending in -rpt is reserved for the runner's report-only continuations (--continuation)")
    if a.continuation and (not a.id.endswith("-rpt") or a.targets is not None):
        fail("--continuation is for one job whose id ends in -rpt, and not with --targets")
    if a.kind in ("cover", "testgap") and not COVER_ID_RE.fullmatch(a.id):
        fail("a %s id must look like fa<tag><NN> (two final digits), as the grader derives the test file from it" % a.kind)
    if not BRIEF_RE.fullmatch(a.brief):
        fail("brief must be a plain file name ending .md")
    brief_path = os.path.join(BRIEFS, a.brief)
    if not os.path.isfile(brief_path):
        fail("brief %s does not exist in %s" % (a.brief, BRIEFS))
    try:
        with open(brief_path, "rb") as bf:
            brief_head = bf.read(4096)
    except OSError:
        fail("brief %s cannot be read in %s" % (a.brief, BRIEFS))
    if not brief_head.strip():
        fail("brief %s is empty: a job without its task is never queued" % a.brief)
    if not HEX_RE.fullmatch(a.base):
        fail("base must be 7-40 lowercase hex digits")
    if not re.fullmatch(r"[0-9]{1,4}", a.turns) or int(a.turns) < 1:
        fail("turns must be a positive integer (max 9999)")
    if a.repo not in REPOS:
        fail("repo must be one of: " + ", ".join(REPOS))
    if a.repo != DEFAULT_REPO and a.kind != "logtriage":
        fail("a job in another repository must be a logtriage (no grading or coverage there)")
    if a.targets is not None:
        if a.pkg is not None:
            fail("--pkg and --targets are not given together (each target line names its package)")
        if a.kind not in ("hunt", "logtriage"):
            fail("--targets is for hunt and logtriage jobs only")
    else:
        if a.fanout is not None:
            fail("--fanout needs --targets")
        if a.pkg is None:
            fail("--pkg is required (or --targets FILE)")
        if not pkg_ok(a.repo, a.pkg):
            fail("pkg must be a path under one of %s (no .., no trailing slash)" % PKG_ROOTS.replace("|", ", "))
    if a.other != "-" and not HEX_RE.fullmatch(a.other):
        fail("other must be - or 7-40 lowercase hex digits")
    if a.tags != "-" and not TAGS_RE.fullmatch(a.tags):
        fail("tags must be - or comma-separated build tags")
    files = "-"
    if a.files:
        for f in a.files:
            for part in f.split(","):
                if not FILE_RE.fullmatch(part) or not safe_path(part):
                    fail("bad file path: %r" % part)
        files = ",".join(p for f in a.files for p in f.split(",") if p)
    if a.regex != "-" and (not RE_RE.fullmatch(a.regex) or len(a.regex) > 200):
        fail("re has characters outside [A-Za-z0-9_^$|()./*+?-]")

    # kind-specific rules
    if a.kind in ("cover", "testgap"):
        if files == "-" or a.regex == "-":
            fail("%s needs --files and --re" % a.kind)
        if a.other != "-" or a.tags != "-":
            fail("%s takes no --other or --tags" % a.kind)
    elif a.kind == "fixtest":
        if a.regex == "-":
            fail("fixtest needs --re naming the failing test (for example ^TestName$)")
        if a.other != "-":
            fail("fixtest takes no --other")
    elif a.kind == "hunt":
        if files != "-" or a.regex != "-":
            fail("hunt takes no --files or --re (its tests are named TestHunt...)")
    elif a.kind == "logtriage":
        if a.other != "-" or a.tags != "-" or files != "-" or a.regex != "-":
            fail("logtriage takes only the common fields")

    for d in ("pending", "running", "done", "held"):
        os.makedirs(os.path.join(ROOT, d), exist_ok=True)

    if a.targets is not None:
        fan_out(a, files)
        return

    try:
        where = job_where(a.id, ("pending", "running"))
    except Refuse as e:
        fail(str(e))
    if where:
        fail("a job with id %s is already in %s" % (a.id, where))

    if a.kind == "logtriage" and a.repo == DEFAULT_REPO:
        add_gate_note(os.path.join(BRIEFS, a.brief), a.base)

    stamp = datetime.datetime.now().strftime("%Y%m%d%H%M%S")
    name = "%s-%d-%s-%s.job" % (a.prio, 0 if a.open else 1, stamp, a.id)
    fields = [a.id, a.kind, a.brief, a.base, a.turns, a.pkg, a.other, a.tags, files, a.regex]
    if a.repo != DEFAULT_REPO:
        fields.append(a.repo)  # 11th field only for another repository; default-repository lines stay ten fields
    line = " ".join(fields) + "\n"
    final = os.path.join(ROOT, "pending", name)
    tmp = os.path.join(ROOT, "pending", ".%s.%s.tmp" % (name, rnd()))  # not *.job, so the runner never sees it half-written
    try:
        with excl_open(tmp) as f:
            f.write(line.encode("utf-8"))
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, final)
    except BaseException:
        try_remove(tmp)
        raise
    print(final)


main()
