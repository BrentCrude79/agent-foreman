r"""Put one job in the standing queue. No model involved.

Usage (always with python -I):
  python -I drafts_enqueue.py --prio 1|2|3 [--open] --kind hunt|cover|testgap|fixtest|logtriage --id ID
      --brief NAME.md --base HEX --turns N --pkg internal/x [--other HEX|-] [--tags T|-] [--files F ...] [--re RE]

Job file: <queue>/pending/<prio>-<open>-<yyyymmddHHMMSS>-<id>.job, one line of ten space-separated fields:
  id kind brief base turns pkg other tags files re        ("-" for a field the kind does not use)
  plus an 11th field, the repository key, only for a job in a repository other than the first one in DRAFTS_REPOS.
open: 0 = open-area job (sorts first inside its priority class), 1 = not.
Settings (drafts.env, or the environment): DRAFTS_HOME, DRAFTS_ROOT (queue root, default <home>/queue),
DRAFTS_BRIEFS (brief folder, default <home>/briefs), DRAFTS_REPOS, DRAFTS_PKG_ROOTS, DRAFTS_GATE_REPO.
Exit 0 = written (prints the path), 2 = refused (prints why).
"""
import argparse
import datetime
import os
import re
import sys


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



def fail(msg):
    print("refused: " + msg)
    sys.exit(2)


def safe_path(p):
    return ".." not in p.split("/") and not p.startswith("/") and "//" not in p and not p.endswith("/")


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
        tmp = brief_path + ".gatenote.tmp"
        with open(tmp, "w", encoding="utf-8", newline="\n") as f:
            f.write(text.rstrip("\n") + "\n\n" + note)
        os.replace(tmp, brief_path)
        print("gate note: %d named files the gate refuses" % note.count("\n- "))
    except Exception as e:  # the note is a help, not a gate
        print("gate note skipped: %s" % type(e).__name__)


def main():
    ap = argparse.ArgumentParser(prog="drafts_enqueue.py")
    ap.add_argument("--prio", required=True)
    ap.add_argument("--open", action="store_true")
    ap.add_argument("--kind", required=True)
    ap.add_argument("--id", required=True)
    ap.add_argument("--brief", required=True)
    ap.add_argument("--base", required=True)
    ap.add_argument("--turns", required=True)
    ap.add_argument("--pkg", required=True)
    ap.add_argument("--other", default="-")
    ap.add_argument("--tags", default="-")
    ap.add_argument("--files", nargs="+", default=None)
    ap.add_argument("--re", dest="regex", default="-")
    ap.add_argument("--repo", default=DEFAULT_REPO)  # a key in DRAFTS_REPOS that the runner maps to a repository
    try:
        a = ap.parse_args()
    except SystemExit:
        sys.exit(2)

    if a.prio not in ("1", "2", "3"):
        fail("prio must be 1, 2 or 3")
    if a.kind not in KINDS:
        fail("kind must be one of " + ", ".join(KINDS))
    if not ID_RE.match(a.id) or len(a.id) > 60:
        fail("id must match [a-z0-9-]+ (max 60)")
    if a.kind in ("cover", "testgap") and not COVER_ID_RE.match(a.id):
        fail("a %s id must look like fa<tag><NN> (two final digits), as the grader derives the test file from it" % a.kind)
    if not BRIEF_RE.match(a.brief):
        fail("brief must be a plain file name ending .md")
    if not os.path.isfile(os.path.join(BRIEFS, a.brief)):
        fail("brief %s does not exist in %s" % (a.brief, BRIEFS))
    if not HEX_RE.match(a.base):
        fail("base must be 7-40 lowercase hex digits")
    if not re.fullmatch(r"[0-9]{1,4}", a.turns) or int(a.turns) < 1:
        fail("turns must be a positive integer (max 9999)")
    if a.repo not in REPOS:
        fail("repo must be one of: " + ", ".join(REPOS))
    if a.repo != DEFAULT_REPO and a.kind != "logtriage":
        fail("a job in another repository must be a logtriage (no grading or coverage there)")
    if a.repo != DEFAULT_REPO and a.pkg == "-":
        pass  # no package in another repository
    elif not PKG_RE.match(a.pkg) or not safe_path(a.pkg):
        fail("pkg must be a path under one of %s (no .., no trailing slash)" % PKG_ROOTS.replace("|", ", "))
    if a.other != "-" and not HEX_RE.match(a.other):
        fail("other must be - or 7-40 lowercase hex digits")
    if a.tags != "-" and not TAGS_RE.match(a.tags):
        fail("tags must be - or comma-separated build tags")
    files = "-"
    if a.files:
        for f in a.files:
            for part in f.split(","):
                if not FILE_RE.match(part) or not safe_path(part):
                    fail("bad file path: %r" % part)
        files = ",".join(p for f in a.files for p in f.split(",") if p)
    if a.regex != "-" and (not RE_RE.match(a.regex) or len(a.regex) > 200):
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
    suffix = "-" + a.id + ".job"
    for d in ("pending", "running"):
        for n in os.listdir(os.path.join(ROOT, d)):
            if n.endswith(suffix) and n.split("-", 3)[-1] == a.id + ".job":
                fail("a job with id %s is already in %s" % (a.id, d))

    if a.kind == "logtriage" and a.repo == DEFAULT_REPO:
        add_gate_note(os.path.join(BRIEFS, a.brief), a.base)

    stamp = datetime.datetime.now().strftime("%Y%m%d%H%M%S")
    name = "%s-%d-%s-%s.job" % (a.prio, 0 if a.open else 1, stamp, a.id)
    fields = [a.id, a.kind, a.brief, a.base, a.turns, a.pkg, a.other, a.tags, files, a.regex]
    if a.repo != DEFAULT_REPO:
        fields.append(a.repo)  # 11th field only for another repository; default-repository lines stay ten fields
    line = " ".join(fields) + "\n"
    final = os.path.join(ROOT, "pending", name)
    tmp = os.path.join(ROOT, "pending", "." + name + ".tmp")  # not *.job, so the runner never sees it half-written
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write(line)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, final)
    print(final)


main()
