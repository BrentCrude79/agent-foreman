r"""Static gate for code that the local drafting model writes. No model involved.

The model may run only go test/vet/build/list/doc/env/version and gofmt, inside its own worktree. Before any of
its code runs (its own commands, through the shims in shim/, and the runner's checks, the graders and fuzzing),
this checks the command line and every file the worktree changed. It stops accidents and crude tricks, not a
well-hidden attack: a real sandbox is the boundary this gate does not replace.

  python -I drafts_gate.py shim <go|gofmt> - <args...>   exit 0 = run it, 3 = refused
  (the third argument is ignored: the worktree is taken from the working folder, never from git)
  python -I drafts_gate.py check <worktree>                           files only; exit 0 or 3
"""
import bisect
import fnmatch
import os
import re
import subprocess
import sys
import time


HERE = os.path.dirname(os.path.abspath(__file__))
# Strict mode is the gate as the shims run it ("shim"), on the model's own command line. Then nothing comes from the
# environment: settings come only from the drafts.env beside this script, exactly as typed (no $VAR or ~ expansion),
# and a path setting that is not absolute counts as unset, so a variable on the model's command line can never point
# the gate at other lists, other worktree roots or another log. "check" (the runner and the graders) and imports
# keep the environment first.
STRICT = __name__ == "__main__" and sys.argv[1:2] == ["shim"]


def _conf(key, default=""):
    """A setting: the environment first, then drafts.env (the file named by DRAFTS_ENV, else the one beside this
    script). Lines are KEY=VALUE or KEY="VALUE"; $HOME and ~ expand. In strict mode: only the drafts.env beside this
    script, the first line for the key, as typed."""
    if not STRICT and key in os.environ:
        return os.environ[key]
    path = os.path.join(HERE, "drafts.env") if STRICT else (os.environ.get("DRAFTS_ENV") or os.path.join(HERE, "drafts.env"))
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                m = re.match(r"\s*(?:export\s+)?%s=(.*?)\s*$" % re.escape(key), line)
                if m:
                    v = m.group(1)
                    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                        v = v[1:-1]
                    return v if STRICT else os.path.expanduser(os.path.expandvars(v))
    except OSError:
        pass
    return default


def _is_abs(p):
    """An absolute path as typed: /x, \\x, or a drive letter with a slash (C:/x, C:\\x)."""
    return bool(p) and (os.path.isabs(p) or p[:1] in "/\\" or bool(re.match(r"^[A-Za-z]:[\\/]", p)))


def _abs_path(p):
    """p when it can be used as a path: in strict mode only an absolute path, as typed; "" otherwise."""
    if not STRICT:
        return p
    return p if _is_abs(p) else ""


# The gate log (one line per shim call). The runner counts its lines to see that the model's commands went through
# the gate, so both must name the same file: DRAFTS_GATE_LOG, else gate.log beside these scripts for both (the
# runner's default is the same). In the shims a DRAFTS_GATE_LOG that is set but not an absolute path refuses.
_LOG_SETTING = _conf("DRAFTS_GATE_LOG")
LOG = _abs_path(_LOG_SETTING) or os.path.join(HERE, "gate.log")
# One or more worktree roots, <repo>/.claude/worktrees, separated by "|". When DRAFTS_WORKTREES is empty the roots
# come from the repository table DRAFTS_REPOS (key=path pairs). No roots at all refuses everything.
_WT = _conf("DRAFTS_WORKTREES")
if not _WT.strip():
    _WT = "|".join(os.path.join(kv.split("=", 1)[1], ".claude", "worktrees")
                   for kv in _conf("DRAFTS_REPOS").split() if "=" in kv and kv.split("=", 1)[1])
# Each root also counts by its resolved name: the system reports the working folder that way (macOS: /private/var for
# /var). Both spellings name the same configured folder.
WORKTREE_ROOTS = []
for _w in _WT.split("|"):
    if _abs_path(_w.strip()):
        for _r in (os.path.normpath(_w), os.path.realpath(_w)):
            if os.path.normcase(_r) + os.sep not in WORKTREE_ROOTS:
                WORKTREE_ROOTS.append(os.path.normcase(_r) + os.sep)
SETENV_PREFIX = _conf("DRAFTS_SETENV_PREFIX", "APP_")
# The prefix must look like NAME_ (capital letters and digits, then one underscore): an empty or odd prefix would
# let t.Setenv set any variable. Anything else allows no Setenv call at all (fails closed).
if not re.fullmatch(r"[A-Z][A-Z0-9]*_", SETENV_PREFIX):
    SETENV_PREFIX = ""

# os/user reads the runner's user name, ids and home folder.
DENY_IMPORTS = {"os/exec", "syscall", "unsafe", "plugin", "C", "runtime/cgo", "net/rpc", "net/smtp", "log/syslog",
                "os/user"}
DENY_PREFIXES = ("net/http", "net/rpc/", "golang.org/x/sys", "golang.org/x/net", "internal/syscall")
# Handler tests may use net/http and httptest's recorded requests, never a client,
# server, listener or dial (the shims' dead proxy stays). Every other net/http/* package is still refused.
# ProxyFromEnvironment reads the proxy variables.
HTTP_OK_IMPORTS = {"net/http", "net/http/httptest"}
HTTP_DENY = {"Client", "DefaultClient", "DefaultTransport", "Transport", "Get", "Post", "PostForm", "Head", "Server",
             "ListenAndServe", "ListenAndServeTLS", "Serve", "ServeTLS", "NewFileTransport", "NewFileTransportFS",
             "ProxyFromEnvironment"}
HTTPTEST_OK = {"NewRequest", "NewRecorder", "ResponseRecorder"}
# crypto/tls and net/textproto open sockets themselves (the shims' dead proxy does not apply to them). Their
# configuration, certificate and parsing types stay allowed (tls.Config, tls.Certificate, textproto.Reader);
# dialing and listening do not.
SOCKET_DENY = {"crypto/tls": {"Dial", "DialWithDialer", "Dialer", "Listen", "NewListener"},
               "net/textproto": {"Dial"}}
# Packages whose names the selector checks read, so a dot import (which drops the name) is refused for each.
NO_DOT_IMPORT = {"os", "net", "net/http", "net/http/httptest", "crypto/tls", "net/textproto", "io/ioutil",
                 "path/filepath"}
# t.Setenv only for a name with the configured prefix (DRAFTS_SETENV_PREFIX) set to t.TempDir(), directly or through
# a name declared `x := t.TempDir()` in the statement just before the call. Every Setenv token must start such a
# call, so a method value (set := t.Setenv) is refused too.
SETENV_WORD = re.compile(r"\bSetenv\b")
_SETENV_NAME = r'"' + re.escape(SETENV_PREFIX) + r'[A-Z0-9_]+"'
SETENV_OK = re.compile(r'\bt\.Setenv\(\s*' + _SETENV_NAME +
                       r'\s*,\s*(?:t\.TempDir\(\)|([A-Za-z_][A-Za-z0-9_]*))\s*\)') if SETENV_PREFIX \
    else re.compile(r"(?!)")  # never matches: no valid prefix, so every Setenv is refused
# Between `x := t.TempDir()` and the Setenv that uses x only other allowed Setenv calls may stand, each after exactly
# one ; or newline.
SETENV_CHAIN = (r'[ \t]*(?:;|\n)\s*(?:t\.Setenv\(\s*' + _SETENV_NAME +
                r'\s*,\s*(?:t\.TempDir\(\)|[A-Za-z_][A-Za-z0-9_]*)\s*\)[ \t]*(?:;|\n)\s*)*\Z')
TESTING_TYPES = {"*testing.T", "*testing.B", "*testing.F"}
SHORT_DECL_KEYWORDS = re.compile(r"^\s*(?:(?:if|for|switch|select|case|else|go|defer)\b\s*)+")
# The Go source text of the escape format "\\u%04x" is not a UNC path.
UNC_FORMAT_OK = "\\\\u%04x"
# "net" is allowed only for value types and parsers (no sockets, lookups or adapter reads).
NET_OK = {
    "IP", "IPv4", "IPMask", "IPNet", "IPAddr", "UDPAddr", "TCPAddr", "UnixAddr", "Addr", "Conn", "PacketConn",
    "Listener", "Pipe", "ParseIP", "ParseCIDR", "CIDRMask", "IPv4Mask", "IPv4len", "IPv6len", "IPv4bcast",
    "IPv4allsys", "IPv4allrouter", "IPv4zero", "IPv6zero", "IPv6unspecified", "IPv6loopback",
    "IPv6interfacelocalallnodes", "IPv6linklocalallnodes", "IPv6linklocalallrouters", "HardwareAddr", "ParseMAC",
    "JoinHostPort", "SplitHostPort", "AddrError", "ParseError", "InvalidAddrError", "UnknownNetworkError",
    "DNSError", "OpError", "Error", "ErrClosed", "ErrWriteToConnected", "Flags", "FlagUp", "FlagBroadcast",
    "FlagLoopback", "FlagPointToPoint", "FlagMulticast", "FlagRunning", "Interface", "Buffers",
}
# Hostname reads the machine's name and TempDir reads TMP or TEMP (a test's own temp folder is t.TempDir(), a
# testing method that no os selector rule reads).
OS_DENY = {
    "StartProcess", "FindProcess", "Process", "ProcAttr", "Remove", "RemoveAll", "Rename", "Chmod", "Chown",
    "Lchown", "Chtimes", "Symlink", "Link", "Truncate", "Setenv", "Unsetenv", "Clearenv", "Getenv", "LookupEnv",
    "Environ", "ExpandEnv", "UserHomeDir", "UserConfigDir", "UserCacheDir", "Chdir", "Hostname", "TempDir",
}
# File calls: the standard calls that open, list or create a path on the file system, each with the indexes of its
# path arguments. (os's calls that remove, rename, link or change a file are refused outright by OS_DENY. io/fs
# names are relative to an fs.FS value, which refuses a name that starts with a separator, so the root that matters
# is os.DirFS's argument.) A path whose leading literal starts at a root or a drive (/x, \x, C:x, C:) names a place
# outside the worktree. A call in WRITE_CALLS (it creates or writes) may not take a path that starts with any literal
# (a test writes only under t.TempDir(): filepath.Join(t.TempDir(), "x") or a name bound to it) or that holds ".."
# in a literal. A file call used as a value (f := os.WriteFile) is refused: its path would never be read. A path may
# not climb above the worktree root through ".." parts, and the gate refuses what it cannot read in a path
# (check_path_arg).
FILE_CALLS = {
    "os": {"Open": (0,), "OpenFile": (0,), "Create": (0,), "ReadFile": (0,), "WriteFile": (0,), "ReadDir": (0,),
           "Stat": (0,), "Lstat": (0,), "Readlink": (0,), "Mkdir": (0,), "MkdirAll": (0,), "MkdirTemp": (0,),
           "CreateTemp": (0,), "DirFS": (0,), "CopyFS": (0,), "OpenRoot": (0,), "OpenInRoot": (0,)},
    "io/ioutil": {"ReadFile": (0,), "WriteFile": (0,), "ReadDir": (0,), "TempDir": (0,), "TempFile": (0,)},
    "path/filepath": {"Walk": (0,), "WalkDir": (0,), "Glob": (0,), "EvalSymlinks": (0,)},
    # Fix pass 1 (P2-5): net/http opens ServeFile's name itself, and http.Dir("/") serves from that folder.
    # ServeFileFS, FileServerFS and FS take an fs.FS (names relative to it, like io/fs); ServeContent's name only
    # picks a content type.
    "net/http": {"ServeFile": (2,), "Dir": (0,)},
}
# Names in FILE_CALLS that are types: a use that is not a conversion (var d http.Dir, func f(d http.Dir)) passes;
# a conversion, also with the type in parentheses, is read like a call. A type alias or a type parameter standing for
# http.Dir is a known limit.
FILE_TYPES = {"net/http": {"Dir"}}
# Fix pass 1 (owner 12-09, FM-V012-Q6 "Narrow it"): a literal that is only a drive ("C:") names that drive's current
# folder where a path is built, so it is refused in a file call's path and in any argument of a Join; elsewhere
# ("d:" + key) it is a key prefix and passes.
JOIN_CALLS = {"path/filepath": {"Join"}, "path": {"Join"}}
DRIVE_ONLY = re.compile(r"^[A-Za-z]:$")
# Fix pass 1 (P2-7): the testing flags that write a file or a folder (src/testing of go1.27.4 and go1.27.1), set
# from the test itself (flag.Set, flag.Lookup(..).Value.Set, os.Args in TestMain) where no command-line check
# sees them. test.artifacts writes under test.outputdir (or _artifacts in the package folder). A flag inside a longer
# argument string ("-test.v -test.trace=x", split later) counts too. A flag name built from data is a known limit.
TEST_FLAG_FILE = re.compile(r"(?:^|\s)-{0,2}test\.(?:outputdir|artifacts|coverprofile|gocoverdir|memprofile|"
                            r"cpuprofile|blockprofile|mutexprofile|trace|testlogfile|fuzzcachedir)(?:[=\s]|$)")
# Method names the gate rules, refused as a literal (or a + run) that is exactly the name: reflect's MethodByName or
# a Method(i).Name compare reaches them with no selector in the code (Setenv: api-review-sg6port-1201 P2-3; the
# Unsafe ones: fix pass 1, P2-4).
RULED_NAMES = {"Setenv", "UnsafePointer", "UnsafeAddr"}
# OpenFile counts as a write whatever its flags; OpenRoot's root takes writes through the returned os.Root.
WRITE_CALLS = {
    "os": {"OpenFile", "Create", "WriteFile", "Mkdir", "MkdirAll", "MkdirTemp", "CreateTemp", "CopyFS", "OpenRoot"},
    "io/ioutil": {"WriteFile", "TempDir", "TempFile"},
}
# reflect's Value.UnsafePointer gives an unsafe.Pointer (raw memory) with no import of unsafe; UnsafeAddr gives an
# address. Refused as identifiers in code (not inside a string or a comment).
UNSAFE_IDENTS = re.compile(r"\bUnsafe(?:Pointer|Addr)\b")
BAD_EXT = (".s", ".S", ".c", ".h", ".cc", ".cpp", ".cxx", ".hh", ".hpp", ".m", ".mm", ".f", ".F", ".for", ".f90",
           ".swig", ".swigcxx", ".syso", ".sx", ".hxx", ".sh", ".ps1", ".bat", ".cmd", ".exe", ".dll")
BAD_NAMES = {"go.mod", "go.sum", "go.work", "go.work.sum"}
BAD_DIRECTIVES = ("//go:linkname", "#cgo", "//export ", "//go:cgo_")
# Lists named by the configuration (an example of each ships in lists/). A missing or unreadable list refuses
# everything: the gate fails closed.
LIST_NAMES = "DRAFTS_LIST_REFUSED_NAMES"
LIST_LITERALS = "DRAFTS_LIST_REFUSED_LITERALS"
LIST_ALLOW = "DRAFTS_LIST_ALLOWED_LITERALS"


def read_list(key):
    path = _abs_path(_conf(key))
    if not path:
        raise Refused("the list %s is not configured%s" % (key, " (as an absolute path in drafts.env)" if STRICT else ""))
    try:
        with open(path, encoding="utf-8") as f:
            return [ln.strip() for ln in f.read().splitlines() if ln.strip() and not ln.lstrip().startswith("#")]
    except OSError:
        raise Refused("the list %s cannot be read (%s)" % (key, path))


# the built-in part of the literal rule: a drive-letter or UNC path, or an ssh folder. Windows turns / into \, so a
# UNC path written with forward slashes or with the two mixed (//host, //host/share, /\host\share, //./C:/x) opens a
# network share too, and \??\ (or a bare \??) names an NT path. The host may hold a space but not start with a space
# or a tab (only those two: another space character such as U+00A0 is refused), and it ends at a colon (no Windows
# server name holds one), so fixtures such as "// note" and "//go:build x" still pass. A literal that is only a
# drive ("C:") is refused only where a path is built (DRIVE_ONLY: a file call's path and any argument of a Join).
BAD_LITERAL_BASE = (r"^[A-Za-z]:[\\/]|^\\\\|^[\\/]{2}[\\/]*[^\\/ \t:][^\\/:]*(?:[\\/]|$)"
                    r"|^[\\/]\?\?(?:[\\/]|$)|\.ssh")
# An allow-list entry never lifts the built-in part: an allowed literal is still judged by it (fix pass 1, P3-6).
BUILTIN_LITERAL = re.compile(BAD_LITERAL_BASE, re.I)
BAD_LITERAL = None
REFUSED_NAMES = None
LITERAL_OK = None


def load_lists():
    """Read the three lists once per run; any failure refuses (called before any judgement)."""
    global BAD_LITERAL, REFUSED_NAMES, LITERAL_OK
    pats = read_list(LIST_LITERALS)
    BAD_LITERAL = re.compile("|".join([BAD_LITERAL_BASE] + ["(?:%s)" % p for p in pats]), re.I)
    REFUSED_NAMES = [p.lower() for p in read_list(LIST_NAMES)]
    LITERAL_OK = frozenset(read_list(LIST_ALLOW))  # exact match only
STRING = re.compile(r'"(?:\\.|[^"\\\n])*"|`[^`]*`')
CHAR = re.compile(r"'(?:\\.|[^'\\\n])+'")

GO_BOOL = {
    "test": {"v", "short", "failfast", "cover", "json", "benchmem", "x", "n"},
    "vet": {"json"},
    "build": {"v", "x", "n"},
    "list": {"json", "e", "deps", "test", "find"},
    "doc": {"all", "short", "u", "src", "c", "cmd"},
    "env": {"json"},
    "version": set(),
    "fmt": {"n", "x"},
}
GO_VALUE = {
    "test": {"run", "skip", "count", "timeout", "covermode", "coverprofile", "coverpkg", "fuzz", "fuzztime",
             "fuzzminimizetime", "parallel", "cpu", "bench", "benchtime", "shuffle", "list", "tags", "vet"},
    "vet": {"tags"},
    "build": {"tags"},
    "list": {"f", "tags"},
    "doc": set(),
    "env": set(),
    "version": set(),
    "fmt": set(),
}
GOFMT_BOOL = {"l", "d", "s", "e", "w"}
GOFMT_VALUE = {"r"}


class Refused(Exception):
    pass


def log(verdict, top, args):
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write("%s %s %s %s\n" % (time.strftime("%m-%d %H:%M:%S"), verdict, os.path.basename(top or "-"),
                                       " ".join(args)[:300]))
    except OSError:
        pass


# A Windows device name (CON, NUL, COM1, LPT1 and the rest), with or without an extension: it names no file.
WIN_DEVICE = re.compile(r"^(?:con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³]|conin\$|conout\$)"
                        r"[ ]*(?:\..*)?$", re.I)


def safe_path(value, what):
    v = value.replace("\\", "/")
    if not v or re.match(r"^[A-Za-z]:", v) or v.startswith("/") or ".." in v.split("/") or ":" in v:
        raise Refused("%s must be a relative path inside the worktree: %r" % (what, value))
    # Windows trims trailing dots and spaces from a path component, so "sub/.. " or "..." as a
    # folder could name a folder the check above never saw. Only "." and go's "..." pattern may end in a dot.
    for c in v.split("/"):
        if c != c.rstrip(". ") and c not in (".", "..."):
            raise Refused("%s has a part ending in a dot or space: %r" % (what, value))
        # a part starting with a space, or a device name, names no file in the worktree
        if c != c.lstrip(" ") or WIN_DEVICE.match(c):
            raise Refused("%s has a part that is a device name or starts with a space: %r" % (what, value))
        # an 8.3 short name (GIT~1) can name .git or .claude
        if re.search(r"~[0-9]", c):
            raise Refused("%s has a part that looks like a short (8.3) name: %r" % (what, value))
    # nor a file the gate protects (go.mod, a listed name, anything in .git or .claude), for every path go or gofmt
    # takes (a package, a file, -C, -coverprofile, -coverpkg)
    parts = v.lower().split("/")
    if bad_name(v) or ".git" in parts or ".claude" in parts:
        raise Refused("%s may not name %r" % (what, value))


def check_flags(args, bools, values, positional_ok):
    i = 0
    while i < len(args):
        a = args[i]
        if a.startswith("-") and a not in ("-",):
            name, eq, val = a.lstrip("-").partition("=")
            if name in bools:
                if eq and val not in ("true", "false"):
                    raise Refused("flag -%s takes no value here" % name)
            elif name in values:
                if not eq:
                    i += 1
                    if i >= len(args):
                        raise Refused("flag -%s needs a value" % name)
                    val = args[i]
                if name == "coverprofile":
                    safe_path(val, "-coverprofile")
                if name == "coverpkg":
                    # a comma-separated list of package patterns, each judged as a path
                    for p in val.split(","):
                        safe_path(p, "-coverpkg")
                if name == "vet" and not re.fullmatch(r"[a-z,]+", val):
                    raise Refused("-vet=%s" % val)
            else:
                raise Refused("flag -%s is not allowed (only %s)" % (name, ", ".join(sorted(bools | values))))
        else:
            positional_ok(a)
        i += 1


def check_go_args(args):
    args = list(args)
    if args[:1] == ["-C"]:
        if len(args) < 2:
            raise Refused("-C needs a folder")
        safe_path(args[1], "-C folder")
        args = args[2:]
    elif args and args[0].startswith("-C="):
        safe_path(args[0][3:], "-C folder")
        args = args[1:]
    if not args or args[0] not in GO_BOOL:
        raise Refused("only go %s are allowed" % ", ".join(sorted(GO_BOOL)))
    sub, rest = args[0], args[1:]
    if sub == "env" and any(a in ("-w", "-u") or a.startswith(("-w=", "-u=")) for a in rest):
        raise Refused("go env may only read")

    def positional(a):
        if sub in ("env", "doc"):
            # a package path or symbol, never a folder outside the worktree
            if not re.fullmatch(r"[A-Za-z0-9_./]+", a) or ".." in a or a.startswith("/"):
                raise Refused("argument %r" % a)
            return
        safe_path(a, "package or file")

    check_flags(rest, GO_BOOL[sub], GO_VALUE[sub], positional)
    return sub


def check_gofmt_args(args):
    check_flags(args, GOFMT_BOOL, GOFMT_VALUE, lambda a: safe_path(a, "gofmt path"))


def scan_code(text):
    """The code with each comment replaced by a space, and every string literal in it, read token by token (a
    rune such as '"' never shifts where strings start and end)."""
    out, lits, i, n = [], [], 0, len(text)
    while i < n:
        c = text[i]
        if c == '"' or c == "`" or c == "'":
            m = (STRING if c != "'" else CHAR).match(text, i)
            if m:
                out.append(m.group(0))
                if c != "'":
                    lits.append(m.group(0))
                i = m.end()
                continue
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j == -1 else j
            out.append(" ")
            i = j
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j == -1 else j + 2
            # go reads a comment that holds a newline as a newline (it can end a statement or a var spec)
            out.append("\n" if "\n" in text[i:j] else " ")
            i = j
            continue
        out.append(c)
        i += 1
    return "".join(out), lits


GO_ESCAPE = re.compile(r"\\(?:x([0-9A-Fa-f]{2})|u([0-9A-Fa-f]{4})|U([0-9A-Fa-f]{8})|([0-7]{3})|([abfnrtv\\'\"]))")
SIMPLE_ESCAPES = {"a": "\a", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t", "v": "\v", "\\": "\\",
                  "'": "'", '"': '"'}


def go_literal_value(lit):
    """The value of a Go string literal: a raw string is its text (carriage returns dropped, as go does), an
    interpreted one has its escapes decoded the way go does (\\x and octal escapes are bytes, \\u and \\U are UTF-8
    code points). An escape the gate cannot read refuses."""
    if lit.startswith("`"):
        return lit[1:-1].replace("\r", "")
    body, out, i = lit[1:-1], bytearray(), 0
    while i < len(body):
        if body[i] != "\\":
            out += body[i].encode("utf-8", "replace")
            i += 1
            continue
        m = GO_ESCAPE.match(body, i)
        if not m:
            raise Refused("a string escape the gate cannot read")
        hx, u4, u8, octal, simple = m.groups()
        if simple:
            out += SIMPLE_ESCAPES[simple].encode()
        elif hx or octal:
            v = int(hx, 16) if hx else int(octal, 8)
            if v > 0xFF:
                raise Refused("a string escape the gate cannot read")
            out.append(v)
        else:
            v = int(u4 or u8, 16)
            out += (chr(v) if v <= 0x10FFFF and not 0xD800 <= v <= 0xDFFF else "�").encode("utf-8")
        i = m.end()
    return out.decode("utf-8", "replace")


PACKAGE_CLAUSE = re.compile(r"\bpackage\s+[A-Za-z_][A-Za-z0-9_]*")
IMPORT_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*|\.")
SPACE_SEMI = re.compile(r"[\s;]*")
SPACE = re.compile(r"\s*")


def import_path(lit):
    """The path of one import spec's string literal. A raw string is its text; an interpreted string with any escape
    is refused (no real import needs one, and an escape could spell a denied path)."""
    if lit.startswith("`"):
        return lit[1:-1]
    if "\\" in lit:
        raise Refused("import path written with an escape: not allowed")
    return lit[1:-1]


def imports_of(code):
    """Every import spec in the file. Go allows imports only right after the package
    clause, so this reads that section the way the grammar does: import decls, single or in parentheses, specs split
    by newlines or ';', an optional name ('.', '_' or an identifier), then a "..." or `...` path. Anything else in
    an import decl is refused, so the deny lists see every path go would."""
    found = []  # (alias or None, path)
    pm = PACKAGE_CLAUSE.search(code)
    if not pm:
        return found
    n = len(code)

    def spec(i):
        alias = None
        am = IMPORT_NAME.match(code, i)
        if am:
            alias = am.group(0)
            i = SPACE.match(code, am.end()).end()
        sm = STRING.match(code, i)
        if not sm or sm.group(0)[0] not in "\"`":
            raise Refused("an import spec the gate cannot read")
        return alias, import_path(sm.group(0)), sm.end()

    i = pm.end()
    while True:
        i = SPACE_SEMI.match(code, i).end()
        if not (code.startswith("import", i) and (i + 6 >= n or not (code[i + 6].isalnum() or code[i + 6] == "_"))):
            break
        i = SPACE.match(code, i + 6).end()
        if i < n and code[i] == "(":
            i += 1
            while True:
                i = SPACE_SEMI.match(code, i).end()
                if i >= n:
                    raise Refused("an import block with no end")
                if code[i] == ")":
                    i += 1
                    break
                alias, path, i = spec(i)
                found.append((alias, path))
        else:
            alias, path, i = spec(i)
            found.append((alias, path))
    return found


def bound_just_before(code, start, ident):
    """Whether the statement right before the Setenv at start (other allowed Setenv calls aside) is exactly
    `ident := t.TempDir()`. A short variable declaration makes a new variable in that block and nothing runs between
    it and the Setenv, so the value is t.TempDir()'s whatever else the file or the package does with the name. (A
    scan of the whole file's bindings misses a parameter after a brace in the signature, `var x string = ...`,
    `(x) = ...`, `&(x)`, a package-level x in another file, and a for header that starts on the next line.)"""
    window = code[max(0, start - 4000):start]
    m = re.search(r"([{;\n])[ \t]*%s[ \t]*:=[ \t]*t[ \t]*\.[ \t]*TempDir[ \t]*\([ \t]*\)" % re.escape(ident) +
                  SETENV_CHAIN, window)
    if not m:
        return False
    # a name list carried over from a line before (`a,` newline, blank lines, `x := ...`) is not a single-name
    # declaration
    return not (m.group(1) == "\n" and window[:m.start(1)].rstrip().endswith(","))


def blank_literals(code):
    """The code with the inside of every string and rune literal blanked (same length, so positions match), for
    checks that must not read words inside a literal as code."""
    out, i, n = [], 0, len(code)
    while i < n:
        c = code[i]
        if c in "\"`'":
            m = (STRING if c != "'" else CHAR).match(code, i)
            if m:
                out.append(c + " " * (m.end() - i - 2) + code[m.end() - 1])
                i = m.end()
                continue
        out.append(c)
        i += 1
    return "".join(out)


def signature_groups(blank, pos):
    """The parenthesised lists (receiver, parameters, results) of the func whose keyword ends at pos, read with
    balanced brackets so `interface{}` or `struct{}` in a parameter type does not end the signature."""
    groups, depth, i, n, start, opener = [], 0, pos, len(blank), 0, ""
    # go puts no semicolon after the func keyword, so `func` newline `h(t tt)` is one signature; only the space right
    # after the keyword is skipped (a newline later ends a func type).
    while i < n and blank[i] in " \t\n":
        i += 1
    while i < n:
        c = blank[i]
        if c in "([{":
            if depth == 0:
                if c == "{":
                    break  # the body (or a result type's own brace, after every list)
                start, opener = i + 1, c
            depth += 1
        elif c in ")]}":
            if depth == 0:
                break  # this func was itself inside a list, as a parameter's type
            depth -= 1
            if depth == 0 and opener == "(":
                groups.append(blank[start:i])
        elif depth == 0 and c in ";=,\n":
            break
        i += 1
    return groups


def split_top(text, sep):
    """text split at each sep that is outside every bracket."""
    parts, depth, cur = [], 0, []
    for c in text:
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        if c == sep and depth == 0:
            parts.append("".join(cur).strip())
            cur = []
        else:
            cur.append(c)
    parts.append("".join(cur).strip())
    return parts


def t_signature_types(blank):
    """The type every func signature (receiver, parameter or result) in the file gives the name t."""
    types = []
    for m in re.finditer(r"\bfunc\b", blank):
        for g in signature_groups(blank, m.end()):
            entries = split_top(g, ",")
            for k, e in enumerate(entries):
                if e == "t":  # grouped names: t takes the type of the next entry that has one
                    nxt = next((mm for mm in (SIG_ENTRY.match(x) for x in entries[k + 1:]) if mm), None)
                    if nxt is not None:
                        types.append(re.sub(r"\s+", "", nxt.group(2)))
                else:
                    mm = SIG_ENTRY.match(e)
                    if mm and mm.group(1) == "t":
                        types.append(re.sub(r"\s+", "", mm.group(2)))
    return types


def t_short_declared(blank):
    """Whether any `:=` (including if/for/switch/case headers and name lists split over lines) declares t."""
    for m in re.finditer(r":=", blank):
        end, lhs = m.start(), ""
        while True:
            b = max(blank.rfind(c, 0, end) for c in "{};\n(")
            lhs = blank[b + 1:end] + lhs
            # go takes any number of blank or comment-only lines after a comma, so the walk goes on past them
            if b >= 0 and blank[b] == "\n" and blank[:b].rstrip().endswith(","):
                end = b
                continue
            break
        if re.search(r"(?<![\w.])t(?!\w)", SHORT_DECL_KEYWORDS.sub("", lhs)):
            return True
    return False


# A go name starts with a Unicode letter or _ (`é` is a name); python's \w holds every letter and digit go allows,
# so a list such as `é, t` is read through to t.
GO_NAME = r"[^\W\d]\w*"
VAR_NAMES = re.compile(r"\s*((?:%s\s*,\s*)*%s)" % (GO_NAME, GO_NAME))
# one signature entry: a whole name, then its type, with or without space between (go takes `t*fake`, `t[]X`,
# `t...X`)
SIG_ENTRY = re.compile(r"(%s)(?!\w)\s*(\S.*)$" % GO_NAME, re.S)


def t_var_declared(s):
    """Whether a var or const declaration (one spec or a parenthesised block) in s names t."""
    for m in re.finditer(r"\b(?:var|const)\b", s):
        j = m.end()
        # go puts no semicolon after var or const, so `var` newline `(` opens a block
        while j < len(s) and s[j] in " \t\r\n":
            j += 1
        if j < len(s) and s[j] == "(":
            depth, k = 0, j
            while k < len(s):
                if s[k] == "(":
                    depth += 1
                elif s[k] == ")":
                    depth -= 1
                    if depth == 0:
                        break
                k += 1
            specs = re.split(r"[;\n]", s[j + 1:k])
        else:
            # a newline after a comma never ends a go spec, so the name list is read straight from s, across lines
            # (blank or comment-only ones included; comments are already blanked): `var u,` newline newline
            # `t fake` names t
            nm = VAR_NAMES.match(s, j)
            if nm and "t" in [x.strip() for x in nm.group(1).split(",")]:
                return True
            continue
        for spec in specs:
            names = VAR_NAMES.match(spec)
            if names and "t" in [x.strip() for x in names.group(1).split(",")]:
                return True
    return False


def top_level(blank):
    """The file with everything inside braces blanked: only package-level declarations stay readable."""
    out, depth = [], 0
    for c in blank:
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
        elif depth > 0 and c != "\n":
            c = " "
        out.append(c)
    return "".join(out)


def selectors(name, code):
    """Every selector used on package name. Go allows space, a newline or a comment (a space once stripped) on
    either side of the dot, as in `os .StartProcess`."""
    return set(re.findall(r"\b%s\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)" % re.escape(name), code))


def read_go_source(path, rel):
    """The file as go reads it. Python's text mode would turn a lone CR into a newline, but go keeps a CR inside a
    "..." literal, so every later quote on the line would pair wrongly and a call such as os.Remove would read as
    literal text. CRLF line ends become LF (go treats them alike: a CR is space in code and dropped from a raw
    string); a lone CR, a NUL or bytes that are not UTF-8 are refused."""
    with open(path, "rb") as f:
        data = f.read()
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise Refused("%s: not UTF-8 text" % rel)
    text = text.replace("\r\n", "\n")
    if "\r" in text or "\x00" in text:
        raise Refused("%s: a carriage return outside a line end, or a NUL (the gate would misread the file)" % rel)
    return text


def string_spans(code):
    """(start, end) of every string literal in the code, read token by token as scan_code reads them."""
    spans, i, n = [], 0, len(code)
    while i < n:
        c = code[i]
        if c in "\"`'":
            m = (STRING if c != "'" else CHAR).match(code, i)
            if m:
                if c != "'":
                    spans.append((i, m.end()))
                i = m.end()
                continue
        i += 1
    return spans


# Fix set 12-09 (S6) and fix pass 1 (P2-1, P3-5, review 2 P2-1). Go folds string literals joined by + into one constant,
# through grouping parentheses and through conversions such as string(":") or S(":") (type S string). Between two
# literals of one run stand closing parentheses, one +, then opening parentheses or a name and a parenthesis (T( or
# pkg.T(). A parenthesis after ), ] or }, or one that holds a comma at its level, is a call's: it ends the run. A name
# with one argument, T(x), is a conversion or a call and the gate cannot tell which (a method or a shadowed name
# called string included), so the run is cut there into segments and every union of neighbouring segments is judged:
# a conversion folds them, a call's result stands between them. A run with more than SOFT_MAX such cuts is refused.
CHAIN_GAP = re.compile(r"[\s)]*\+(?:[\s(]|[A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)?\s*\()*")
# Keywords that may stand right before a grouping parenthesis.
GROUP_KEYWORDS = {"return", "case", "if", "for", "switch", "range", "go", "defer", "else", "select", "var", "const"}
SOFT_MAX = 12


def brackets(blank):
    """One pass over the code (literals blanked): each ( and ) mapped to its partner, and the set of ( that hold a
    comma at their own level (a call with more than one argument). None when the brackets do not balance (a closer
    that does not match the open bracket, or a bracket left open): Go would not compile the file, and the readers
    below would see runs and calls that are not there, so the gate refuses it (fix pass 2, P3-3)."""
    partner, comma, stack = {}, set(), []
    opener = {")": "(", "]": "[", "}": "{"}
    for i, c in enumerate(blank):
        if c in "([{":
            stack.append(i)
        elif c in opener:
            if not stack or blank[stack[-1]] != opener[c]:
                return None
            j = stack.pop()
            if c == ")":
                partner[i], partner[j] = j, i
        elif c == "," and stack and blank[stack[-1]] == "(":
            comma.add(stack[-1])
    return None if stack else (partner, comma)


def paren_kind(blank, k, comma):
    """The ( at k: "group" after an operator, a grouping keyword or nothing; "soft" after any other name, with one
    argument (a conversion or a call); "call" after ), ] or }, or with a comma at its level."""
    p = k - 1
    while p >= 0 and blank[p].isspace():
        p -= 1
    if p < 0:
        return "group"
    if blank[p] in ")]}":
        return "call"
    if not (blank[p].isalnum() or blank[p] == "_"):
        return "group"
    q = p
    while q > 0 and (blank[q - 1].isalnum() or blank[q - 1] == "_"):
        q -= 1
    if blank[q:p + 1] in GROUP_KEYWORDS:
        return "group"
    return "call" if k in comma else "soft"


def joint(code, blank, br, a, b):
    """How the literal ending at a and the one starting at b are joined: "hard" (one constant), "soft" (a conversion
    or a call stands between them) or None (not one run)."""
    if not CHAIN_GAP.fullmatch(code, a, b):
        return None
    partner, comma = br
    kind = "hard"
    for j in range(a, b):
        if code[j] == ")":
            k = partner.get(j)
            if k is None:
                return None
        elif code[j] == "(":
            k = j
        else:
            continue
        pk = paren_kind(blank, k, comma)
        if pk == "call":
            return None
        if pk == "soft":
            kind = "soft"
    return kind


def literal_runs(code, blank, br, spans):
    """The runs of literals Go may fold into one constant, each a list of segments: a segment is the span indexes
    joined hard, and neighbouring segments are joined soft. Every literal is in exactly one run, and a run starts
    only at its first literal (linear time; fix pass 1, P3-5)."""
    runs = []
    for k in range(len(spans)):
        kind = joint(code, blank, br, spans[k - 1][1], spans[k][0]) if k else None
        if kind == "hard":
            runs[-1][-1].append(k)
        elif kind == "soft":
            runs[-1].append([k])
        else:
            runs.append([[k]])
    return runs


def readings(segments):
    """Every value a run may stand for, as flat lists: each union of neighbouring segments. The first
    len(segments) are the ones that start at the first segment, the whole run last of them."""
    out = []
    for i in range(len(segments)):
        acc = []
        for seg in segments[i:]:
            acc = acc + seg
            out.append(acc)
    return out


def chain_value(raws):
    """A run of literals as written (the raw texts joined) and as Go decodes it."""
    return "".join(r[1:-1] for r in raws), "".join(go_literal_value(r) for r in raws)


def judge_literal(rel, written, decoded, interpreted):
    """The literal rule on one value (a literal or a run of them), judged both as written (the rule as it stood, so
    nothing it refused is let through) and as Go decodes it. The allow list names values as written, exact match
    only: an allowed value is judged by BUILTIN_LITERAL alone, and its decoded value is spared the rest only when it
    is the same text (fix pass 1, P3-6). The escape-format exemption UNC_FORMAT_OK is the source text of an escape: it
    applies only to the written form of a value that starts with an interpreted literal ("..."), never to a raw
    string or to a decoded value (fix pass 1, P2-6)."""
    shown = written[len(UNC_FORMAT_OK):] if interpreted and written.startswith(UNC_FORMAT_OK) else written
    allowed = written in LITERAL_OK
    for lit, rule in ((shown, BUILTIN_LITERAL if allowed else BAD_LITERAL),
                      (decoded, BUILTIN_LITERAL if allowed and decoded == written else BAD_LITERAL)):
        if rule.search(lit):
            raise Refused("%s: path or name %r" % (rel, lit[:80]))


def call_args(blank, i):
    """The (start, end) of each argument of the call whose ( is at i, read with literals blanked so a comma or a
    bracket inside a string does not count; None when the call never closes."""
    args, depth, start, n = [], 0, i + 1, len(blank)
    for j in range(i + 1, n):
        c = blank[j]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            if depth == 0:
                if c != ")":
                    return None
                if blank[start:j].strip():
                    args.append((start, j))
                return args
            depth -= 1
        elif c == "," and depth == 0:
            args.append((start, j))
            start = j + 1
    return None


# What may stand in a path argument before its first literal for that literal to lead the path: parentheses and
# names, so the literal is the argument itself, inside parentheses, or the first argument of a call
# (filepath.Join("/", x), string("/x"), fmt.Sprintf("/%s", x)). A + or a comma before it means something else leads.
# A run whose value is empty never leads: the next run leads if only a comma or a + stands between (fix pass 1,
# P2-2: filepath.Join("", "/x") is "/x").
HEAD_PREFIX = re.compile(r"[\s()\w.]*")
HEAD_NEXT = re.compile(r"[\s()]*[,+][\s()\w.]*")
ROOTED = re.compile(r"^[\\/]|^[A-Za-z]:")
# A ".." part of a path (fix pass 1, P2-3), with either separator; a part of dots and spaces counts too (Windows
# drops trailing dots and spaces from a name, so ".. " is "..").
# A path part made of dots only at the end of a value ("x/.", ".") or at its start ("./x", ".."): a call next to it
# could complete a ".." part (fix pass 2). At the start a space counts like a dot (". /y"), as in DOTDOT.
DOTS_LAST = re.compile(r"(?:^|[\\/])\.+$")
DOTS_FIRST = re.compile(r"^\.[. ]*(?:[\\/]|$)")
DOTDOT = re.compile(r"(?:^|(?<=[\\/]))\.\.[. ]*(?=[\\/]|$)")
# Go ends a statement at a line end after a name (fix pass 1, P1-1): os.ReadFile, a newline, then ( is a value and a
# parenthesised expression, not a call. Comments are gone by now (one holding a newline reads as a newline).
SPACE_INLINE = re.compile(r"[ \t]*")
# Two literals of one + run with a call or a conversion between them that is not itself a run of literals
# ("C" + string(58) + "/x", review 2 P2-1): the gap is ) +, operands joined by +, then + and ( or T(.
BETWEEN = re.compile(r"[\s)]*\+(?P<mid>.*?)\+(?:[\s(]|[A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)?\s*\()*", re.S)
# A name (not a selector) with one argument that holds a number (a conversion takes exactly one): string(58),
# string(rune(47)), S(46) for type S string (review 2 P2-1). A number inside [ ] is an index; one inside a string literal
# is blanked.
LOCAL_CALL = re.compile(r"(?<![\w.])[A-Za-z_]\w*\s*\(")
NUMBER = re.compile(r"(?<![\w.])\d")
INDEX = re.compile(r"\[[^\[\]]*\]")


def runs_in(code, spans, where, s, e):
    """The literal runs inside the argument [s, e), each cut to the argument: [start, end, segments of raw texts]."""
    out, prev, i = [], None, bisect.bisect_left(spans, (s,))
    while i < len(spans) and spans[i][0] < e:
        r, g = where[i]
        raw = code[spans[i][0]:spans[i][1]]
        if prev and prev[0] == r:
            if prev[1] == g:
                out[-1][2][-1].append(raw)
            else:
                out[-1][2].append([raw])
            out[-1][1] = spans[i][1]
        else:
            out.append([spans[i][0], spans[i][1], [[raw]]])
        prev = (r, g)
        i += 1
    return out


def braced(blank, s, e, starts):
    """Which of the positions starts (sorted, inside [s, e)) stand inside a { opened in [s, e): a function literal's
    body or a composite literal's element, whose value can be the argument's own (review 2 P1-1)."""
    out, stack, opened, it = set(), [], 0, iter(starts)
    nxt = next(it, None)
    for i in range(s, e):
        while nxt is not None and nxt <= i:
            if opened:
                out.add(nxt)
            nxt = next(it, None)
        c = blank[i]
        if c in "([{":
            stack.append(c)
            opened += c == "{"
        elif c in ")]}" and stack:
            opened -= stack.pop() == "{"
    return out


def suffix_values(segs):
    """The decoded values a run (segments of raw texts) may end with: each reading that ends at its last segment."""
    return [chain_value(sum(segs[j:], []))[1] for j in range(len(segs))]


def prefix_values(segs):
    """The decoded values a run may start with: each reading that starts at its first segment."""
    return [chain_value(sum(segs[:j + 1], []))[1] for j in range(len(segs))]


def lead_runs(blank, runs, s):
    """The runs that lead a path argument starting at s: the first run when only grouping, names and selectors stand
    before it (HEAD_PREFIX), then each next run while every run before it folds to "" (HEAD_NEXT)."""
    out, pos, prefix = [], s, HEAD_PREFIX
    for start, end, segs in runs:
        if not prefix.fullmatch(blank, pos, start):
            break
        out.append((start, end, segs))
        if chain_value(sum(segs, []))[1]:
            break
        pos, prefix = end, HEAD_NEXT
    return out


def fold_risk(left, leads, right):
    """Why a call or a conversion between the run left and the run right (segments of raw texts) of a path could
    change the path's verdict if the gate could fold it, or "" when it cannot (fix pass 2, owner 12-09: the gate does
    not chase paths built by expressions; it refuses only where folding matters). The call's value is unknown, so:
    after a leading run that may end as "" or one letter, it could complete a root ("" + f() + "x") or a drive
    ("C" + f() + "/x"); beside a path part made of dots only, it could complete a ".." part ("." + f() + "./x").
    Elsewhere ("testdata/" + t.Name() + ".golden") the call passes. This is a tripwire for a part that a literal
    begins and the call completes; a path that calls build on their own (f() + "" + g()) is not chased."""
    lefts = suffix_values(left)
    if leads and any(len(v) < 2 and (not v or (v.isascii() and v.isalpha())) for v in lefts):
        return "a leading part that could become a root or a drive"
    if any(DOTS_LAST.search(v) for v in lefts) or any(DOTS_FIRST.match(v) for v in prefix_values(right)):
        return "a part of dots that could become .."
    return ""


def call_between(blank, a, b):
    """Whether the gap [a, b) between two literals is a + run with a call or a conversion in it: the middle is
    operands joined by + (names, selectors, index and call brackets) and holds a ( at its own level. A ) that closes
    a group opened before the first literal, and a ( still open at the second, keep the run: ("C" + f(x)) + "/x"
    and "C" + (f(x) + "/x") are both one + run."""
    m = BETWEEN.fullmatch(blank, a, b)
    if not m:
        return False
    depth, call = 0, False
    for c in m.group("mid"):
        if c in "([":
            call = call or (c == "(" and depth == 0)
            depth += 1
        elif c in ")]":
            depth = max(depth - 1, 0)
        elif depth == 0 and not (c.isalnum() or c in "_.+" or c.isspace()):
            return False
    return call


def sliced(blank, br, end):
    """Whether the literal run ending at end is sliced or indexed ("x/etc"[1:]), through grouping parentheses."""
    partner, comma = br
    i = end
    while i < len(blank) and (blank[i].isspace() or blank[i] == ")"):
        if blank[i] == ")" and (i not in partner or paren_kind(blank, partner[i], comma) != "group"):
            return False
        i += 1
    return i < len(blank) and blank[i] == "["


def most_dotdots(segs):
    """The most ".." parts the run may hold: each cut is a conversion (folded) or a call (a break), so the run is some
    split of its segments into neighbouring unions, and this is the most over every split."""
    best = [0] * (len(segs) + 1)
    for j in range(1, len(segs) + 1):
        best[j] = max(best[i] + len(DOTDOT.findall(chain_value(sum(segs[i:j], []))[1])) for i in range(j))
    return best[-1]


def check_path_arg(rel, what, code, blank, br, spans, where, s, e, write):
    """The rules on one path argument [s, e) of a file call. The gate reads only string literals there, so it refuses
    a rune literal, a number passed to a local name (a conversion), a call or conversion between the literals of a
    + run where folding it could change the verdict (fold_risk), and a sliced literal; a literal inside a function or
    composite literal may be the path itself. Then: a
    write not led by a literal; a lead value not at a root or a drive; no literal that is only a drive; a write with
    no ".."; and no more ".." parts than the file's folder is deep below the worktree root (go test runs in the
    package folder)."""
    arg = blank[s:e]
    if "'" in arg:
        raise Refused("%s: a rune literal in a %s path (the gate reads only string literals there)" % (rel, what))
    partner, comma = br
    for m in LOCAL_CALL.finditer(blank, s, e):
        k = m.end() - 1
        inner = blank[k + 1:partner.get(k, k)]
        if k not in comma and NUMBER.search(INDEX.sub("", INDEX.sub("", inner))):
            raise Refused("%s: a number converted or passed to %s in a %s path (the gate reads only string literals "
                          "there)" % (rel, m.group(0)[:-1].strip(), what))
    runs = runs_in(code, spans, where, s, e)
    lead = lead_runs(blank, runs, s)
    lead_ends = {end for start, end, segs in lead}
    ends, begins = {end: segs for start, end, segs in runs}, {start: segs for start, end, segs in runs}
    i = bisect.bisect_left(spans, (s,))
    while i + 1 < len(spans) and spans[i + 1][0] < e:
        if where[i][0] != where[i + 1][0] and call_between(blank, spans[i][1], spans[i + 1][0]):
            why = fold_risk(ends[spans[i][1]], spans[i][1] in lead_ends, begins[spans[i + 1][0]])
            if why:
                raise Refused("%s: a call or a conversion between the literals of a + run in a %s path, beside %s "
                              "(the gate cannot fold it)" % (rel, what, why))
        i += 1
    inner = braced(blank, s, e, [r[0] for r in runs])
    for start, end, segs in runs:
        if sliced(blank, br, end):
            raise Refused("%s: a sliced or indexed literal in a %s path (the gate cannot read its value)" % (rel, what))
        if start in inner:
            for r in readings(segs):
                v = chain_value(r)[1]
                if ROOTED.match(v):
                    raise Refused("%s: %s path %r starts at a root or a drive (inside a function or composite "
                                  "literal)" % (rel, what, v[:80]))
    for start, end, segs in lead:
        for head in prefix_values(segs):
            if ROOTED.match(head):
                raise Refused("%s: %s path %r starts at a root or a drive (outside the worktree)"
                              % (rel, what, head[:80]))
    if runs and write and HEAD_PREFIX.fullmatch(blank, s, runs[0][0]):
        raise Refused("%s: %s writes to a literal path %r (a test writes only under t.TempDir(), for example "
                      "filepath.Join(t.TempDir(), \"x\"))" % (rel, what, chain_value(sum(runs[0][2], []))[1][:80]))
    for start, end, segs in runs:
        if write and start in inner:
            raise Refused("%s: %s writes to a literal path %r (inside a function or composite literal)"
                          % (rel, what, chain_value(sum(segs, []))[1][:80]))
    up = 0
    for start, end, segs in runs:
        values = [chain_value(r)[1] for r in readings(segs)]
        for v in values:
            if DRIVE_ONLY.match(v):
                raise Refused("%s: %s path holds a drive alone %r (it names that drive's current folder)"
                              % (rel, what, v))
        if write:
            for v in values:
                if ".." in v:
                    raise Refused("%s: %s writes to a path holding .. (%r)" % (rel, what, v[:80]))
        up += most_dotdots(segs)
    if up > rel.count("/"):
        raise Refused("%s: %s path climbs %d folders up, above the worktree root (%s is %d below it)"
                      % (rel, what, up, rel, rel.count("/")))


def check_file_calls(rel, code, blank, imports, br, spans, runs):
    """The file-call rules (FILE_CALLS: check_path_arg on each path argument, and no file call used as a value) and
    the drive rule in Join calls (JOIN_CALLS, any argument)."""
    where = {}
    for r, run in enumerate(runs):
        for g, seg in enumerate(run):
            for k in seg:
                where[k] = (r, g)
    partner = br[0]
    for alias, imp in imports:
        table, joins = FILE_CALLS.get(imp, {}), JOIN_CALLS.get(imp, set())
        if not table and not joins:
            continue
        name = alias or imp.rsplit("/", 1)[-1]
        for m in re.finditer(r"\b%s\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)" % re.escape(name), blank):
            fn = m.group(1)
            if fn not in table and fn not in joins:
                continue
            what = "%s.%s" % (name, fn)
            j = SPACE_INLINE.match(blank, m.end()).end()
            if fn in FILE_TYPES.get(imp, ()):
                # A type: var d http.Dir and func f(d http.Dir) pass; a conversion is read like a call, also when the
                # type is in parentheses ((http.Dir)("/")); a method expression (http.Dir.Open) takes a Dir as its
                # first argument, so it is refused.
                a, b = m.start(), j
                while True:
                    a2 = a - 1
                    while a2 >= 0 and blank[a2].isspace():
                        a2 -= 1
                    if b < len(blank) and blank[b] == ")" and a2 >= 0 and blank[a2] == "(" and partner.get(b) == a2:
                        a, b = a2, SPACE_INLINE.match(blank, b + 1).end()
                        continue
                    break
                if b < len(blank) and blank[b] == ".":
                    raise Refused("%s: a method expression on %s (its receiver is a path)" % (rel, what))
                if b >= len(blank) or blank[b] != "(":
                    continue
                j = b
            elif j >= len(blank) or blank[j] != "(":
                if fn in joins:
                    continue  # a Join used as a value is a known limit, like a path held in a name
                raise Refused("%s: %s used as a value (a file call's path is read only where it is called)"
                              % (rel, what))
            args = call_args(blank, j)
            if args is None or (fn in table and len(args) <= max(table[fn])):
                raise Refused("%s: a %s call the gate cannot read" % (rel, what))
            if fn in joins:
                for s, e in args:
                    for start, end, segs in runs_in(code, spans, where, s, e):
                        for r in readings(segs):
                            v = chain_value(r)[1]
                            if DRIVE_ONLY.match(v):
                                raise Refused("%s: %s holds a drive alone %r (it names that drive's current folder)"
                                              % (rel, what, v))
                continue
            write = fn in WRITE_CALLS.get(imp, ())
            for k in table[fn]:
                check_path_arg(rel, what, code, blank, br, spans, where, args[k][0], args[k][1], write)


def check_go_file(path, rel):
    text = read_go_source(path, rel)
    for d in BAD_DIRECTIVES:
        if d in text:
            raise Refused("%s: directive %s" % (rel, d.strip()))
    code, literals = scan_code(text)
    # Selectors and Setenv are read with literal contents blanked: a word inside a string is not code ("no net.
    # Skipping" or t.Run("Setenv works") must not be refused).
    blank = blank_literals(code)
    for alias, imp in imports_of(code):
        # On a case-insensitive file system go finds a standard package under any letter case: `import x "OS/exec"`
        # or `import "NET"` builds a second copy that no deny list names. A standard-library path (no dot in its
        # first part) must be ASCII lower case, so a letter Python does not lower-case (U+017F) cannot stand in for
        # one the file system folds. A module path with no dot (`module MyApp`) is held to the same rule.
        if (imp != imp.lower() or not imp.isascii()) and "." not in imp.split("/", 1)[0]:
            raise Refused("%s: import %s (a standard package, or any path with no dot in its first part, must be "
                          "ASCII lower case)" % (rel, imp))
        if imp not in HTTP_OK_IMPORTS and (imp in DENY_IMPORTS or imp.lower().startswith(DENY_PREFIXES)):
            raise Refused("%s: import %s" % (rel, imp))
        if imp in NO_DOT_IMPORT and alias == ".":
            raise Refused("%s: dot import of %s" % (rel, imp))
        name = alias or imp.rsplit("/", 1)[-1]
        if imp == "net":
            for sel in selectors(name, blank):
                if sel not in NET_OK:
                    raise Refused("%s: net.%s (only addresses and parsers)" % (rel, sel))
        if imp == "os":
            for sel in selectors(name, blank):
                if sel in OS_DENY:
                    raise Refused("%s: os.%s" % (rel, sel))
        if imp == "net/http":
            for sel in selectors(name, blank):
                if sel in HTTP_DENY:
                    raise Refused("%s: http.%s (requests, handlers and recorders only)" % (rel, sel))
        if imp in SOCKET_DENY:
            for sel in selectors(name, blank):
                if sel in SOCKET_DENY[imp]:
                    raise Refused("%s: %s.%s (no sockets)" % (rel, name, sel))
        if imp == "net/http/httptest":
            for sel in selectors(name, blank):
                if sel not in HTTPTEST_OK:
                    raise Refused("%s: httptest.%s (only NewRequest and NewRecorder)" % (rel, sel))
    # t.TempDir() and t.Setenv are only the testing package's own when t is the testing type. A package-level t (seen
    # from every file of the package) is refused in every file; in a file that calls Setenv, t may only be declared
    # as a *testing.T, *testing.B or *testing.F parameter, and "testing" must be the standard package.
    if t_var_declared(top_level(blank)):
        raise Refused("%s: a package-level declaration of t (it would stand in for the test's t)" % rel)
    # reflect's MethodByName reaches t.Setenv (any name and value) by name, so a literal that is exactly "Setenv" is
    # refused (MethodByName or a Method(i).Name compare); t.Run("Setenv works") and removed-code tests such as
    # MethodByName("OldMethod") pass. Literals joined by + ("Set" + "env") are one constant and judged joined; a name
    # built at run time (strings.Join) or a method chosen by index is a known limit (README), and t.Chdir is not
    # ruled at all. The same holds for "UnsafePointer" and "UnsafeAddr" (RULED_NAMES), and a literal naming a testing
    # flag that writes a file (flag.Set("test.cpuprofile", p) in TestMain) is refused.
    spans = string_spans(code)
    br = brackets(blank)
    if br is None:
        raise Refused("%s: the gate cannot read this file (its brackets do not balance outside strings and comments)"
                      % rel)
    runs = literal_runs(code, blank, br, spans)
    joins = []
    for run in runs:
        if len(run) > SOFT_MAX + 1:
            raise Refused("%s: a run of literals with more than %d conversions or calls between its parts (the gate "
                          "judges every way it may fold)" % (rel, SOFT_MAX))
        joins.extend(r for r in readings([[code[spans[k][0]:spans[k][1]] for k in seg] for seg in run]) if len(r) > 1)
    for raws in [[raw] for raw in literals] + joins:
        value = chain_value(raws)[1]
        if value.strip() in RULED_NAMES:
            raise Refused("%s: the literal %s names a method the gate rules" % (rel, "+".join(raws)[:40]))
        if TEST_FLAG_FILE.search(value):
            raise Refused("%s: the literal %s names a testing flag that writes a file" % (rel, "+".join(raws)[:40]))
    m = UNSAFE_IDENTS.search(blank)
    if m:
        raise Refused("%s: %s (raw memory without an unsafe import)" % (rel, m.group(0)))
    setenv_seen = False
    for m in SETENV_WORD.finditer(blank):
        ok = SETENV_OK.match(code, max(0, m.start() - 2))
        if not ok or ok.start() != m.start() - 2:
            raise Refused('%s: Setenv (only t.Setenv("%s...", t.TempDir()))' % (rel, SETENV_PREFIX) if SETENV_PREFIX
                          else "%s: Setenv (DRAFTS_SETENV_PREFIX is not NAME_, so no Setenv is allowed)" % rel)
        # only a bare t: a field or selector t (`x.t.Setenv`, `x.` newline `t.Setenv`) has a type no rule reads
        if blank[:ok.start()].rstrip().endswith("."):
            raise Refused("%s: Setenv on a field or selector named t (only the test's own bare t)" % rel)
        setenv_seen = True
        ident = ok.group(1)
        if ident and not bound_just_before(code, ok.start(), ident):
            raise Refused("%s: Setenv value %s must only ever be t.TempDir(), declared as `%s := t.TempDir()` in the "
                          "statement just before" % (rel, ident, ident))
    if setenv_seen:
        imports = imports_of(code)
        if not any(p == "testing" and a in (None, "", "testing") for a, p in imports) or any(
                p != "testing" and (a or p.rsplit("/", 1)[-1]) == "testing" for a, p in imports):
            raise Refused('%s: Setenv needs the standard "testing" package imported as testing' % rel)
        if any((a or p.rsplit("/", 1)[-1]) == "t" for a, p in imports):
            raise Refused("%s: a package imported as t next to a Setenv (t must be the test's own)" % rel)
        bad = [x for x in t_signature_types(blank) if x not in TESTING_TYPES]
        if bad:
            raise Refused("%s: t declared as %s next to a Setenv (only *testing.T, B or F)" % (rel, bad[0][:40]))
        if t_short_declared(blank) or t_var_declared(blank):
            raise Refused("%s: t declared with := or var next to a Setenv (it would stand in for the test's t)" % rel)
    # Each literal is judged both as written and as go decodes it, and so is each run of literals joined by +
    # ("C:" + `\x`), which go folds into one constant.
    for raws in [[raw] for raw in literals] + joins:
        judge_literal(rel, *chain_value(raws), raws[0][0] == '"')
    check_file_calls(rel, code, blank, imports_of(code), br, spans, runs)


# The gate sees the worktree through git, so git's own view must be trustworthy and complete. The worktree's .git
# must be the plain file git worktree add wrote; the gate's git runs with no fsmonitor and no hooks; git-control
# files the model could use to hide files
# (.gitignore, .gitattributes, .gitmodules, a nested .git) are refused; an untracked folder entry (how git shows a
# nested repository) is refused; ignored files of any kind go compiles are refused; testdata Go files are judged too.
GIT_NAMES = {".git", ".gitignore", ".gitattributes", ".gitmodules"}
BAD_EXT_LOW = tuple(sorted({e.lower() for e in BAD_EXT}))
GIT_SAFE = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"]


def check_dot_git(wt):
    """The worktree's .git must be a plain file naming <repo>/.git/worktrees/<folder name>, where <repo> is three
    levels above the worktree (<repo>/.claude/worktrees/<name>). Anything else could point git at a config or an
    index the model wrote."""
    p = os.path.join(wt, ".git")
    if os.path.islink(p) or not os.path.isfile(p):
        raise Refused("the worktree's .git is not a plain file")
    with open(p, "rb") as f:
        text = f.read(4096).decode("utf-8", "replace")
    if not text.startswith("gitdir: ") or text.rstrip("\r\n").count("\n") != 0:
        raise Refused("the worktree's .git is not a single gitdir line")
    top = os.path.normpath(wt)
    # git writes the resolved path (macOS: /private/var for /var), so the folders above the worktree may be links.
    # The worktree folder itself is never resolved.
    tops = (top, os.path.join(os.path.realpath(os.path.dirname(top)), os.path.basename(top)))
    wants = [os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(t))), ".git", "worktrees",
                          os.path.basename(t)) for t in tops]
    got = text[len("gitdir: "):].strip()
    if os.path.normcase(os.path.normpath(got)) not in [os.path.normcase(os.path.normpath(w)) for w in wants]:
        raise Refused("the worktree's .git points somewhere else")


def _git_on_path():
    """The first git in a PATH folder that is an absolute path (never the current folder), or ""."""
    names = ("git.exe", "git") if os.name == "nt" else ("git",)
    for d in os.environ.get("PATH", "").split(os.pathsep):
        d = d.strip().strip('"')
        if not _is_abs(d):
            continue
        for n in names:
            c = os.path.join(d, n)
            if os.path.isfile(c) and (os.name == "nt" or os.access(c, os.X_OK)):
                return c
    return ""


def git_exe():
    """git by absolute path. A bare "git" lets Windows look in the current folder before PATH, and go build (which
    the model may run) writes <name>.exe into the current folder, so a git.exe the model built in its worktree
    would stand in for git and show no changed files. DRAFTS_GIT must be an absolute path (in the shims, as typed in
    drafts.env; the shim refuses without it). Outside the shims an unset DRAFTS_GIT falls back to the first git in
    an absolute PATH folder."""
    p = _conf("DRAFTS_GIT")
    if STRICT:
        if not _abs_path(p):
            raise Refused("DRAFTS_GIT in drafts.env is not an absolute path to git")
    elif p:
        if not _is_abs(p):
            raise Refused("DRAFTS_GIT must be an absolute path to git (got %r)" % p)
    else:
        p = _git_on_path()
        if not p:
            raise Refused("no git found: set DRAFTS_GIT to the absolute path of git")
    if not os.path.isfile(p):
        raise Refused("DRAFTS_GIT is not a file: %s" % p)
    return p


def git_argv(*args):
    """A git command line with no hooks and no fsmonitor; run it with cwd=HERE (a folder the model cannot write)."""
    return [git_exe()] + GIT_SAFE + list(args)


def git_in(wt, *args):
    return subprocess.run(git_argv("-C", wt, *args), cwd=HERE,
                          capture_output=True, text=True, encoding="utf-8", errors="replace")


def changed_files(wt):
    r = git_in(wt, "status", "--porcelain", "--untracked-files=all", "-z")
    if r.returncode != 0:
        raise Refused("git status failed in %s" % wt)
    entries, parts, i = [], r.stdout.split("\0"), 0
    while i < len(parts):
        p = parts[i]
        if len(p) < 4:
            i += 1
            continue
        code, rel = p[:2], p[3:]
        if "R" in code or "C" in code:
            i += 1  # the next entry is the old name (a rename or copy in the index, `R `, or the work tree, ` R`)
            # a rename takes the old name away, so it is judged as a deletion (`git mv go.mod go.mod.bak` meets the
            # same refusal as deleting go.mod)
            if "R" in code and i < len(parts) and parts[i]:
                entries.append(("D ", parts[i]))
        entries.append((code, rel))
        i += 1
    return entries


def ignored_files(wt):
    """Files .gitignore (or info/exclude, or core.excludesFile) hides from git status. A repository may ignore
    real source paths, so a file the model wrote there would never show as changed, yet go would compile it. A
    fresh drafting worktree holds no ignored file at all."""
    r = git_in(wt, "ls-files", "-z", "-o", "-i", "--exclude-standard")
    if r.returncode != 0:
        raise Refused("git ls-files failed in %s" % wt)
    return [p for p in r.stdout.split("\0") if p]


def bad_name(rel):
    low = rel.lower()
    base = low.rsplit("/", 1)[-1]
    return base in BAD_NAMES or base in GIT_NAMES or base.endswith(BAD_EXT_LOW) \
        or any(fnmatch.fnmatchcase(low, p) or fnmatch.fnmatchcase(base, p) for p in REFUSED_NAMES) \
        or low.startswith("vendor/") or "/vendor/" in low \
        or ".claude" in low.split("/")  # Claude Code settings there would be loaded by a later relaunch


def check_no_go_work_above(wt):
    """go looks for go.work in every folder above the module, so one above the worktree could
    add code the gate never judged. None belongs there."""
    d = os.path.dirname(os.path.normpath(wt))
    while True:
        if os.path.exists(os.path.join(d, "go.work")):
            raise Refused("a go.work above the worktree (%s) is not allowed" % d)
        up = os.path.dirname(d)
        if up == d:
            return
        d = up


def check_worktree(wt):
    check_dot_git(wt)
    check_no_go_work_above(wt)
    for rel in ignored_files(wt):
        # a folder entry is an ignored nested repository, whose files git never lists;
        # bad_name covers every other file type go compiles
        if rel.endswith("/") or rel.lower().endswith(".go") or bad_name(rel):
            raise Refused("ignored file %s is not allowed (git status would not show it)" % rel)
    for code, rel in changed_files(wt):
        if "D" in code:
            # without its go.mod the worktree would build as part of the main checkout's module, and without a
            # git-control file git's view changes
            base = rel.lower().rsplit("/", 1)[-1]
            if base in BAD_NAMES or base in GIT_NAMES:
                raise Refused("deleting %s is not allowed" % rel)
            continue
        if bad_name(rel):
            raise Refused("changed file %s is not allowed" % rel)
        path = os.path.join(wt, rel)
        if rel.endswith("/") or os.path.isdir(path):
            raise Refused("changed folder entry %s is not allowed (a nested repository?)" % rel)
        if rel.lower().endswith(".go"):
            check_go_file(path, rel)


def top_from_cwd():
    """The worktree the model is working in, from the working folder alone (never from git, which reads the .git
    the model can write, so a planted core.worktree could name another, clean worktree)."""
    real = os.path.normpath(os.getcwd())
    low = os.path.normcase(real) + os.sep
    for root in WORKTREE_ROOTS:
        if low.startswith(root) and low != root:
            name = (real + os.sep)[len(root):].split(os.sep)[0]
            if not name or name in (".", ".."):
                break
            return (real + os.sep)[:len(root)] + name
    raise Refused("only inside a worktree under .claude/worktrees (got %s)" % real)


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    try:
        load_lists()
        if mode == "shim":
            tool, args = sys.argv[2], sys.argv[4:]
            top = None
            try:
                if _LOG_SETTING and not _abs_path(_LOG_SETTING):
                    raise Refused("DRAFTS_GATE_LOG in drafts.env is not an absolute path")
                git_exe()  # the shim refuses without an absolute DRAFTS_GIT, for every tool
                top = top_from_cwd()
                check_dot_git(top)  # before anything, for every tool
                if tool == "go":
                    sub = check_go_args(args)
                    if sub in ("test", "vet", "build", "list"):
                        check_worktree(top)
                elif tool == "gofmt":
                    check_gofmt_args(args)
                else:
                    raise Refused("unknown tool %s" % tool)
            except Refused:
                log("REFUSED", top, [tool] + args)
                raise
            log("ok", top, [tool] + args)
        elif mode == "check":
            # git runs from the gate's own folder, so a relative worktree would name another folder for git than
            # for the file checks
            check_worktree(os.path.abspath(sys.argv[2]))
            print("gate ok")
        else:
            raise Refused("usage: shim <go|gofmt> - <args...> (run inside the worktree) | check <worktree>")
    except Refused as e:
        print("GATE REFUSED (safety gate): %s" % e, file=sys.stderr)
        sys.exit(3)


if __name__ == "__main__":
    main()
