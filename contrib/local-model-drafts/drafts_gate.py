r"""Static gate for code that the local drafting model writes. No model involved.

The model may run only go test/vet/build/list/doc/env/version and gofmt, inside its own worktree. Before any of
its code runs (its own commands, through the shims in shim/, and the runner's checks, the graders and fuzzing),
this checks the command line and every file the worktree changed. It stops accidents and crude tricks, not a
well-hidden attack: a real sandbox is the boundary this gate does not replace.

  python -I drafts_gate.py shim <go|gofmt> - <args...>   exit 0 = run it, 3 = refused
  (the third argument is ignored: the worktree is taken from the working folder, never from git)
  python -I drafts_gate.py check <worktree>                           files only; exit 0 or 3
"""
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
WORKTREE_ROOTS = [os.path.normcase(os.path.normpath(w)) + os.sep for w in _WT.split("|") if _abs_path(w.strip())]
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
# in a literal. A file call used as a value (f := os.WriteFile) is refused: its path would never be read.
FILE_CALLS = {
    "os": {"Open": (0,), "OpenFile": (0,), "Create": (0,), "ReadFile": (0,), "WriteFile": (0,), "ReadDir": (0,),
           "Stat": (0,), "Lstat": (0,), "Readlink": (0,), "Mkdir": (0,), "MkdirAll": (0,), "MkdirTemp": (0,),
           "CreateTemp": (0,), "DirFS": (0,), "CopyFS": (0,), "OpenRoot": (0,), "OpenInRoot": (0,)},
    "io/ioutil": {"ReadFile": (0,), "WriteFile": (0,), "ReadDir": (0,), "TempDir": (0,), "TempFile": (0,)},
    "path/filepath": {"Walk": (0,), "WalkDir": (0,), "Glob": (0,), "EvalSymlinks": (0,)},
}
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
# drive ("C:") names that drive's current folder, for example as filepath.Join("C:", x).
BAD_LITERAL_BASE = (r"^[A-Za-z]:[\\/]|^[A-Za-z]:$|^\\\\|^[\\/]{2}[\\/]*[^\\/ \t:][^\\/:]*(?:[\\/]|$)"
                    r"|^[\\/]\?\?(?:[\\/]|$)|\.ssh")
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


# Between two string literals of one constant: a single + with only space and parentheses around it.
CHAIN_GAP = re.compile(r"[\s()]*\+[\s()]*")
# Keywords that may stand right before a grouping parenthesis, and the string conversion (it keeps a constant
# constant); any other name, or ) ] }, before a ( makes it a call's.
GROUP_KEYWORDS = {"return", "case", "if", "for", "switch", "range", "go", "defer", "else", "select", "var", "const",
                  "string"}


def joined(code, blank, a, b):
    """Whether go folds the literal ending at a and the one starting at b into one constant: only a + between them,
    with space and grouping parentheses. A ) that closes a call's arguments ends the run (f("/") + "x" is not "//x")."""
    if not CHAIN_GAP.fullmatch(code, a, b):
        return False
    for j in range(a, b):
        if code[j] != ")":
            continue
        depth, k = 0, j
        while k >= 0:
            depth += {")": 1, "(": -1}.get(blank[k], 0)
            if depth == 0:
                break
            k -= 1
        if k < 0:
            return False
        before = blank[:k].rstrip()
        word = re.search(r"\w+$", before)
        if before[-1:] in (")", "]", "}") or (word and word.group(0) not in GROUP_KEYWORDS):
            return False
    return True


def chain_at(code, blank, spans, k):
    """The literals spans[k], spans[k+1], ... that are joined only by + (go folds them into one constant), as raw
    texts."""
    run = [k]
    while run[-1] + 1 < len(spans) and joined(code, blank, spans[run[-1]][1], spans[run[-1] + 1][0]):
        run.append(run[-1] + 1)
    return [code[spans[j][0]:spans[j][1]] for j in run]


def chain_value(raws):
    """A run of literals as written (the raw texts joined) and as go decodes it."""
    return "".join(r[1:-1] for r in raws), "".join(go_literal_value(r) for r in raws)


def judge_literal(rel, written, decoded):
    """The literal rule on one value, judged both as written (so nothing the rule refused before is let through)
    and as go decodes it (an escape such as \\x43 for C must not hide a path). The allow list names literals as
    written, exact match only."""
    if written in LITERAL_OK:
        return
    for lit in (written, decoded):
        if lit in LITERAL_OK:
            continue
        if lit.startswith(UNC_FORMAT_OK):
            lit = lit[len(UNC_FORMAT_OK):]
        if BAD_LITERAL.search(lit):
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
HEAD_PREFIX = re.compile(r"[\s()\w.]*")
ROOTED = re.compile(r"^[\\/]|^[A-Za-z]:")


def check_file_calls(rel, code, blank, imports):
    """The file-call rules (FILE_CALLS): a path that starts at a root or a drive, a write whose path starts with a
    literal or holds "..", and a file call used as a value."""
    spans = string_spans(code)
    for alias, imp in imports:
        table = FILE_CALLS.get(imp)
        if not table:
            continue
        name = alias or imp.rsplit("/", 1)[-1]
        for m in re.finditer(r"\b%s\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)" % re.escape(name), blank):
            fn = m.group(1)
            if fn not in table:
                continue
            j = SPACE.match(blank, m.end()).end()
            if j >= len(blank) or blank[j] != "(":
                raise Refused("%s: %s.%s used as a value (a file call's path is read only where it is called)"
                              % (rel, name, fn))
            args = call_args(blank, j)
            if args is None or len(args) <= max(table[fn]):
                raise Refused("%s: a %s.%s call the gate cannot read" % (rel, name, fn))
            write = fn in WRITE_CALLS.get(imp, ())
            for k in table[fn]:
                s, e = args[k]
                inside = [sp for sp in spans if s <= sp[0] and sp[1] <= e]
                if inside and HEAD_PREFIX.fullmatch(blank, s, inside[0][0]):
                    head = chain_value(chain_at(code, blank, inside, 0))[1]
                    if ROOTED.match(head):
                        raise Refused("%s: %s.%s path %r starts at a root or a drive (outside the worktree)"
                                      % (rel, name, fn, head[:80]))
                    if write:
                        raise Refused("%s: %s.%s writes to a literal path %r (a test writes only under "
                                      "t.TempDir(), for example filepath.Join(t.TempDir(), \"x\"))"
                                      % (rel, name, fn, head[:80]))
                if write:
                    for q in range(len(inside)):
                        part = chain_value(chain_at(code, blank, inside, q))[1]
                        if ".." in part:
                            raise Refused("%s: %s.%s writes to a path holding .. (%r)" % (rel, name, fn, part[:80]))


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
    # ruled at all.
    spans = string_spans(code)
    chains = [c for c in (chain_at(code, blank, spans, k) for k in range(len(spans))) if len(c) > 1]
    for raws in [[raw] for raw in literals] + chains:
        if chain_value(raws)[1].strip() == "Setenv":
            raise Refused("%s: the literal %s names a method the gate rules" % (rel, "+".join(raws)[:20]))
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
    for raws in [[raw] for raw in literals] + chains:
        judge_literal(rel, *chain_value(raws))
    check_file_calls(rel, code, blank, imports_of(code))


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
    want = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(top))), ".git", "worktrees",
                        os.path.basename(top))
    got = text[len("gitdir: "):].strip()
    if os.path.normcase(os.path.normpath(got)) != os.path.normcase(os.path.normpath(want)):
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
