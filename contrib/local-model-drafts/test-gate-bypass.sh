#!/usr/bin/env bash
# Tests for drafts_gate.py: each known bypass is refused, and ordinary work still passes (a nested repository,
# ignored files go compiles, a rewritten .git, import spellings, deleting go.mod or a git-control file).
#   bash test-gate-bypass.sh [GATE]   (GATE defaults to drafts_gate.py beside this script)
# Builds a scratch repository in a temp folder; touches nothing else; never runs go.
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
T=$(cd "$(dirname "$0")" && pwd)
GATE=${1:-$T/drafts_gate.py}
PY=${DRAFTS_PYTHON:-python3}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
R=$S/repo; mkdir -p "$R/internal/a/testdata/fix"
g() { git -C "$R" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config core.autocrlf false
printf 'module example.test/m\n\ngo 1.22\n' > "$R/go.mod"
printf 'package a\n\nfunc A() int { return 1 }\n' > "$R/internal/a/a.go"
printf 'fixture\n' > "$R/internal/a/testdata/fix/in.txt"
printf '/.claude/\ngen/\n*.log\n' > "$R/.gitignore"
g add -A; g commit -q -m base
cp "$GATE" "$S/drafts_gate.py"
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_WORKTREES="$R/.claude/worktrees" DRAFTS_GATE_LOG="$S/gate.log"
export DRAFTS_LIST_REFUSED_NAMES="$T/lists/refused-names.txt" DRAFTS_LIST_REFUSED_LITERALS="$T/lists/refused-literals.txt"
export DRAFTS_LIST_ALLOWED_LITERALS="$T/lists/allowed-literals.txt"
n=0
fresh() { n=$((n + 1)); W=$R/.claude/worktrees/cc-fq-t$n; g worktree add -q -b "w/t$n" "$W" HEAD 2>/dev/null; }
# expect NAME rc [message part]
expect() {
  local name=$1 want=$2 part=${3:-} out rc
  out=$("$PY" -I "$S/drafts_gate.py" check "$W" 2>&1); rc=$?
  [ "$rc" = "$want" ] || { bad "$name: rc=$rc want $want ($out)"; return; }
  [ -z "$part" ] || grep -qF -- "$part" <<<"$out" || { bad "$name: message '$out' lacks '$part'"; return; }
  ok
}

# ordinary work passes
fresh; printf 'package a\n\nfunc B() int { return 2 }\n' > "$W/internal/a/b.go"; expect "ok new file" 0
printf 'x\n' > "$W/run.log"; expect "ok ignored log" 0
printf 'package fix\n\nfunc F() int { return 3 }\n' > "$W/internal/a/testdata/fix/f.go"; expect "ok clean testdata go" 0
fresh; rm "$W/internal/a/a.go"; expect "ok deletion" 0

# a: .gitignore edits, and ignored files go compiles (at any depth, any case)
fresh; printf '*.s\n' >> "$W/.gitignore"; expect "a gitignore edit" 3 "changed file .gitignore"
fresh; printf '*.s merge=x\n' > "$W/.gitattributes"; expect "a gitattributes" 3 "changed file .gitattributes"
fresh; mkdir -p "$W/internal/a/gen"; printf 'TEXT x(SB),0,$0\n' > "$W/internal/a/gen/z_amd64.s"; expect "a ignored .s" 3 "ignored file internal/a/gen/z_amd64.s"
fresh; mkdir -p "$W/gen/deep"; printf 'package deep\n' > "$W/gen/deep/x.go"; expect "a ignored deep .go" 3 "ignored file gen/deep/x.go"
fresh; mkdir -p "$W/gen"; printf 'module x\n' > "$W/gen/go.mod"; expect "a ignored go.mod" 3 "ignored file gen/go.mod"
fresh; mkdir -p "$W/gen"; printf 'x' > "$W/gen/r.SYSO"; expect "a ignored .SYSO" 3 "ignored file gen/r.SYSO"
fresh; mkdir -p "$W/gen"; printf 'x\n' > "$W/gen/notes.txt"; expect "ok ignored txt" 0

# b: a nested repository (a copy of the worktree's own .git) hides a folder
fresh; mkdir -p "$W/internal/x"; cp "$W/.git" "$W/internal/x/.git"
printf 'package x\n\nimport "os/exec"\n\nvar _ = exec.Command\n' > "$W/internal/x/x.go"; expect "b nested repo" 3 "internal/x/"
fresh; git init -q "$W/internal/y"; printf 'package y\n' > "$W/internal/y/y.go"; expect "b nested git init" 3 "internal/y/"
# (an empty .git folder hides nothing: git still lists the files beside it, and the gate judges them)
fresh; mkdir -p "$W/internal/z/.git"; printf 'package z\n\nimport _ "os/exec"\n' > "$W/internal/z/z.go"; expect "empty .git folder hides nothing" 3 "internal/z/z.go"

# c: testdata Go files are judged like any other
fresh; mkdir -p "$W/internal/a/testdata/e"
printf 'package e\n\nimport "os/exec"\n\nvar _ = exec.Command\n' > "$W/internal/a/testdata/e/e.go"; expect "c testdata os/exec" 3 "internal/a/testdata/e/e.go"

# d: the worktree's .git must be the plain file git wrote
fresh; gd=$(cat "$W/.git"); mkdir -p "$W/fk"; printf 'gitdir: ./fk\n' > "$W/.git"; expect "d relative gitdir" 3 "points somewhere else"
fresh; printf '%s\n' "$(sed 's/cc-fq-t[0-9]*$/cc-fq-t1/' "$W/.git")" > "$W/.git"; expect "d other worktree" 3 "points somewhere else"
fresh; printf '%s\nworktree = x\n' "$(cat "$W/.git")" > "$W/.git"; expect "d two lines" 3 "single gitdir line"
fresh; rm "$W/.git"; mkdir "$W/.git"; expect "d .git folder" 3 "not a plain file"
fresh; printf '%s\r\n' "$(cat "$W/.git")" > "$W/.git"; expect "ok CRLF gitdir" 0

# the _private name rule ignores case
fresh; printf 'package a\n' > "$W/internal/a/x_Private.go"; expect "case: _Private" 3 "x_Private.go"
fresh; printf 'package a\n' > "$W/internal/a/z.S"; expect "case: .S" 3 "z.S"

# every import spec the grammar allows is read
fresh; printf 'package a\n\nimport ("fmt"; "os/exec")\n\nvar _ = fmt.Sprint\n' > "$W/internal/a/c.go"; expect "import: two specs on a line" 3 "import os/exec"
fresh; printf 'package a\n\nimport ( _ "fmt"; x "os/exec" )\n' > "$W/internal/a/c.go"; expect "import: named specs after ;" 3 "import os/exec"
fresh; printf 'package a\n\nimport `os/exec`\n' > "$W/internal/a/c.go"; expect "import: raw-string path" 3 "import os/exec"
fresh; printf 'package a\n\nimport "os/\\x65xec"\n' > "$W/internal/a/c.go"; expect "import: escaped path" 3 "escape"
fresh; printf 'package a\n\nimport "fmt"\nimport (\n\t"strings"\n\t_ "os/exec"\n)\n' > "$W/internal/a/c.go"; expect "import: second import decl" 3 "import os/exec"
fresh; printf 'package a /* x */ ;import (/* c */"strings"; "os/exec"/* d */)\n' > "$W/internal/a/c.go"; expect "import: comments and ;" 3 "import os/exec"
fresh; printf 'package a\n\nimport (\n\t"fmt"\n\t"strings"\n)\n\nconst src = `package m\nimport "os/exec"\n`\n\nvar _ = fmt.Sprint(strings.ToUpper(src))\n' > "$W/internal/a/c.go"; expect "ok import text inside a string" 0
# a nested repository inside an ignored folder
fresh; mkdir -p "$W/gen"; git init -q "$W/gen/x"; printf 'package x\n\nimport _ "os/exec"\n' > "$W/gen/x/x.go"; expect "nested: ignored nested repo" 3 "ignored file gen/x/"
# deleting go.mod or a git-control file
fresh; rm "$W/go.mod"; expect "delete: delete go.mod" 3 "deleting go.mod"
fresh; rm "$W/.gitignore"; expect "delete: delete .gitignore" 3 "deleting .gitignore"
# a go.work above the worktree
fresh; printf 'go 1.22\n' > "$R/.claude/go.work"; expect "go.work above" 3 "go.work above"; rm -f "$R/.claude/go.work"

# the old rules still hold
fresh; printf 'package a\n\nimport _ "os/exec"\n' > "$W/internal/a/c.go"; expect "os/exec" 3
fresh; mkdir -p "$W/internal/k"; printf 'package k\n' > "$W/internal/k/key_private.go"; expect "_private" 3

# the Setenv prefix: the default APP_ allows its own names; an empty or odd prefix allows no Setenv at all
fresh; printf 'package a\n\nimport "testing"\n\nfunc TestS(t *testing.T) { t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"
expect "ok Setenv with the default prefix" 0
DRAFTS_SETENV_PREFIX= expect "empty prefix refuses every Setenv" 3 "no Setenv is allowed"
DRAFTS_SETENV_PREFIX=A expect "a prefix without its underscore refuses every Setenv" 3 "no Setenv is allowed"

# ---- the release review's findings (S1-S6 and the gate's P3s); each case below was a bypass of the old gate
# unless it is marked "ok" (still allowed) or "guard" (already refused; kept so it stays refused).
# expect_cwd runs the check from inside the worktree with Windows' current-folder program lookup on
# (NoDefaultCurrentDirectoryInExePath unset), so a bare "git" would find a git.exe the model built there.
expect_cwd() {
  local name=$1 want=$2 part=${3:-} out rc
  out=$(cd "$W" && env -u NoDefaultCurrentDirectoryInExePath "$PY" -I "$S/drafts_gate.py" check "$W" 2>&1); rc=$?
  [ "$rc" = "$want" ] || { bad "$name: rc=$rc want $want ($out)"; return; }
  [ -z "$part" ] || grep -qF -- "$part" <<<"$out" || { bad "$name: message '$out' lacks '$part'"; return; }
  ok
}
# expect_py NAME PYTHON-STATEMENT: the statement raises drafts_gate.Refused (the lists are loaded first)
expect_py() {
  local out
  out=$("$PY" -I -c "import sys; sys.path.insert(0, sys.argv[1]); import drafts_gate as g
g.load_lists()
try:
    $2
    print('accepted')
except g.Refused:
    print('refused')" "$S" 2>&1)
  [ "$out" = "refused" ] && ok || bad "$1: $out"
}
# S1: a git.exe in the worktree does not stand in for git. The stand-in is Git for Windows' true.exe renamed: it
# prints nothing and exits 0, as the empty go program `go build` could write there would.
GITABS=$(command -v git); [ -f "$GITABS.exe" ] && GITABS=$GITABS.exe
if [ -f /usr/bin/true.exe ]; then
  fresh; cp /usr/bin/true.exe "$W/git.exe"
  printf 'package a\n\nimport _ "os/exec"\n' > "$W/internal/a/e.go"; expect_cwd "S1 planted git.exe (git from PATH)" 3 "not allowed"
  DRAFTS_GIT=$GITABS expect_cwd "S1 planted git.exe (DRAFTS_GIT)" 3 "not allowed"
else
  echo "note: no /usr/bin/true.exe here; the planted git.exe case runs on Windows (Git Bash) only"
fi
fresh; printf 'package a\n\nfunc B() int { return 2 }\n' > "$W/internal/a/b.go"
DRAFTS_GIT=$GITABS expect "ok DRAFTS_GIT absolute" 0
DRAFTS_GIT=git expect "S1 DRAFTS_GIT relative" 3 "absolute path"
DRAFTS_GIT=$S/no-such-git.exe expect "S1 DRAFTS_GIT missing file" 3 "not a file"
# S2: crypto/tls and net/textproto dial and listen on their own; their types stay allowed
fresh; printf 'package a\n\nimport "crypto/tls"\n\nfunc D() { c, _ := tls.Dial("tcp", "example.com:443", nil); _ = c }\n' > "$W/internal/a/d.go"; expect "S2 tls.Dial" 3 "tls.Dial"
fresh; printf 'package a\n\nimport t2 "crypto/tls"\n\nvar D = t2.Dialer{}\n' > "$W/internal/a/d.go"; expect "S2 tls.Dialer aliased" 3 "t2.Dialer"
fresh; printf 'package a\n\nimport "crypto/tls"\n\nvar L = tls.NewListener\n' > "$W/internal/a/d.go"; expect "S2 tls.NewListener" 3 "tls.NewListener"
fresh; printf 'package a\n\nimport "net/textproto"\n\nfunc D() { c, _ := textproto.Dial("tcp", "x:25"); _ = c }\n' > "$W/internal/a/d.go"; expect "S2 textproto.Dial" 3 "textproto.Dial"
fresh; printf 'package a\n\nimport . "crypto/tls"\n\nvar _ = Dial\n' > "$W/internal/a/d.go"; expect "S2 dot import tls" 3 "dot import"
fresh; printf 'package a\n\nimport . "net/textproto"\n\nvar _ = Dial\n' > "$W/internal/a/d.go"; expect "S2 dot import textproto" 3 "dot import"
fresh; printf 'package a\n\nimport "crypto/tls"\n\nvar C = &tls.Config{MinVersion: tls.VersionTLS13}\n' > "$W/internal/a/d.go"; expect "ok tls.Config" 0
# S3: space, comment or newline around the selector dot
fresh; printf 'package a\n\nimport "os"\n\nfunc D() { _, _ = os .StartProcess("x", nil, nil) }\n' > "$W/internal/a/d.go"; expect "S3 space before dot" 3 "os.StartProcess"
fresh; printf 'package a\n\nimport "os"\n\nfunc D() { _ = os/**/.Getenv("X") }\n' > "$W/internal/a/d.go"; expect "S3 comment before dot" 3 "os.Getenv"
fresh; printf 'package a\n\nimport "os"\n\nfunc D() { _ = os.\n\tGetenv("X") }\n' > "$W/internal/a/d.go"; expect "S3 newline after dot" 3 "os.Getenv"
fresh; printf 'package a\n\nimport "net"\n\nfunc D() { _, _ = net . Dial("tcp", "x:1") }\n' > "$W/internal/a/d.go"; expect "S3 net spaced" 3 "net.Dial"
fresh; printf 'package a\n\nimport "net/http"\n\nvar T = &http .Transport{}\n' > "$W/internal/a/d.go"; expect "S3 http spaced" 3 "http.Transport"
# S5: Setenv only as t.Setenv("APP_...", t.TempDir()) or through a name only ever bound to t.TempDir()
st() { fresh; printf 'package a\n\nimport "testing"\n\n%s\n' "$1" > "$W/internal/a/s_test.go"; }
st 'func TestS(t *testing.T) { set := t.Setenv; set("APP_X", "/srv/u") }'; expect "S5 method value" 3 "Setenv"
st 'func f(t *testing.T, dir string) { t.Setenv("APP_X", dir) }

func TestS(t *testing.T) { dir := t.TempDir(); _ = dir; f(t, "/srv/u") }'; expect "S5 parameter" 3 "must only ever be"
st 'func TestS(t *testing.T) { dir := t.TempDir(); dir, err := "/srv/u", error(nil); _ = err; t.Setenv("APP_X", dir) }'; expect "S5 multi-assign" 3 "must only ever be"
st 'func TestS(t *testing.T) { dir := t.TempDir(); p := &dir; *p = "/srv/u"; t.Setenv("APP_X", dir) }'; expect "S5 pointer" 3 "must only ever be"
st 'func TestS(t *testing.T) { dir := t.TempDir(); dir += "/../../srv/u"; t.Setenv("APP_X", dir) }'; expect "S5 compound assignment" 3 "must only ever be"
st 'func TestS(t *testing.T) {
	if true {
		var dir string = "/srv/u"
		t.Setenv("APP_X", dir)
	}
	dir := t.TempDir()
	_ = dir
}'; expect "S5 typed declaration" 3 "must only ever be"
st 'func TestS(t *testing.T) { dir := t.TempDir(); for _, dir = range []string{"/srv/u"} { t.Setenv("APP_X", dir) } }'; expect "S5 guard: range variable" 3 "must only ever be"
st 'func TestS(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("APP_X", dir)
	_ = dir + "/x"
	t.Setenv("APP_Y", t.TempDir())
	other := t.TempDir()
	t.Setenv("APP_Z", other)
}'; expect "ok Setenv forms" 0
# S6: literals are read token by token and judged both as written and with go's escapes decoded
fresh; printf 'package a\n\nvar _, P = %s, "C:\\\\Temp\\\\.ssh\\\\id"\n' "'\"'" > "$W/internal/a/l.go"; expect "S6 rune shifts the view" 3 "path or name"
fresh; printf 'package a\n\nvar P = "\\x43:\\\\Users\\\\x"\n' > "$W/internal/a/l.go"; expect "S6 hex escape drive" 3 "path or name"
fresh; printf 'package a\n\nvar P = "App\\x44ata"\n' > "$W/internal/a/l.go"; expect "S6 hex escape AppData" 3 "path or name"
fresh; printf 'package a\n\nvar P = "\\u002essh"\n' > "$W/internal/a/l.go"; expect "S6 unicode escape" 3 "path or name"
fresh; printf 'package a\n\nvar P = "\\U0000002essh"\n' > "$W/internal/a/l.go"; expect "S6 long unicode escape" 3 "path or name"
fresh; printf 'package a\n\nvar P = "\\103:/Users/x"\n' > "$W/internal/a/l.go"; expect "S6 octal escape drive" 3 "path or name"
fresh; printf 'package a\n\nvar P = "a\\qb"\n' > "$W/internal/a/l.go"; expect "S6 unreadable escape" 3 "escape the gate cannot read"
fresh; printf 'package a\n\nimport "fmt"\n\nvar F = fmt.Sprintf("\\\\u%%04x", 65)\nvar R = %s\nvar N = "tab\\there\\n"\n' "'\"'" > "$W/internal/a/l.go"; expect "ok escapes, format and rune" 0
# P3: -coverprofile may not name a protected file; go doc takes no absolute path
expect_py "P3 coverprofile .git" 'g.check_go_args(["test", "-coverprofile=.git/x"])'
expect_py "P3 coverprofile go.mod" 'g.check_go_args(["test", "-coverprofile", "go.mod"])'
expect_py "P3 coverprofile listed name" 'g.check_go_args(["test", "-coverprofile=c.pem"])'
expect_py "P3 coverprofile .claude" 'g.check_go_args(["test", "-coverprofile=.claude/settings.json"])'
expect_py "P3 go doc absolute" 'g.check_go_args(["doc", "/abs/dir"])'
out=$("$PY" -I -c "import sys; sys.path.insert(0, sys.argv[1]); import drafts_gate as g
g.load_lists(); g.check_go_args(['test', '-coverprofile=c.out', './...']); g.check_go_args(['doc', 'fmt.Println']); print('ok')" "$S" 2>&1)
[ "$out" = ok ] && ok || bad "ok coverprofile c.out and go doc fmt.Println: $out"
# S4: Claude Code settings in the worktree (ignored here, as in a real repository) are refused, at any depth
fresh; mkdir -p "$W/.claude"; printf '{"permissions":{"allow":["Bash"]}}\n' > "$W/.claude/settings.local.json"; expect "S4 .claude settings" 3 ".claude/settings.local.json"
fresh; mkdir -p "$W/internal/.claude"; printf '{}\n' > "$W/internal/.claude/settings.json"; expect "S4 nested .claude" 3 "internal/.claude/settings.json"

# ---- second round (a review of the fix): A1 a Setenv value must be declared `x := t.TempDir()` in the statement
# just before the call; A2 t must be the testing package's own; A3 words inside strings are not code; A4 check mode
# takes a relative worktree; A5 two more non-Go source extensions
st 'func f(t *testing.T, v interface{}, dir string) { t.Setenv("APP_X", dir) }

func TestS(t *testing.T) { dir := t.TempDir(); _ = dir; f(t, nil, "/srv/u") }'; expect "A1 parameter after a brace" 3 "must only ever be"
st 'func f[T interface{ ~int }](t *testing.T, dir string) { t.Setenv("APP_X", dir) }

func TestS(t *testing.T) { dir := t.TempDir(); _ = dir; f[int](t, "/srv/u") }'; expect "A1 generic constraint brace" 3 "must only ever be"
st 'func TestA(t *testing.T) { dir := t.TempDir(); _ = dir }

func TestB(t *testing.T) { var dir string = "/srv/u"; t.Setenv("APP_X", dir) }'; expect "A1 typed var" 3 "must only ever be"
st 'func TestS(t *testing.T) { dir := t.TempDir(); (dir) = "/srv/u"; t.Setenv("APP_X", dir) }'; expect "A1 parenthesised assignment" 3 "must only ever be"
st 'func TestS(t *testing.T) { dir := t.TempDir(); p := &(dir); *p = "/srv/u"; t.Setenv("APP_X", dir) }'; expect "A1 pointer in parentheses" 3 "must only ever be"
st 'func TestA(t *testing.T) { dir := t.TempDir(); _ = dir }

func TestB(t *testing.T) { t.Setenv("APP_X", dir) }'; printf 'package a\n\nvar dir = "/srv/u"\n' > "$W/internal/a/v.go"; expect "A1 package-level name in another file" 3 "must only ever be"
st 'func TestS(t *testing.T) { for dir := t.TempDir(); ; t.Setenv("APP_X", dir) { dir = "/srv/u" } }'; expect "A1 for-loop post statement" 3 "must only ever be"
st 'func TestS(t *testing.T) {
	for
	dir := t.TempDir(); ; t.Setenv("APP_X", dir) {
		dir = "/srv/u"
	}
}'; expect "A1 for header after a newline" 3 "must only ever be"
expect_py "A1 name list over lines" 'c = "func f() {\n\ta,\n\tdir := t.TempDir()\n\tt.Setenv(\"APP_X\", dir)"
    if not g.bound_just_before(c, c.index("t.Setenv"), "dir"): raise g.Refused("x")'
st 'type s struct{ dir string }

func setup(t *testing.T, dir string) { _ = dir }

func TestS(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("APP_X", dir)
	v := s{}
	v.dir = dir
	setup(t, dir)
	t.Run("Setenv works", func(t *testing.T) {})
}'; expect "ok A1 field, helper parameter, Setenv in a string" 0
st 'func TestS(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("APP_A", t.TempDir()); t.Setenv("APP_B", dir)
}'; expect "ok A1 another allowed Setenv between" 0
st 'type tt struct{ *testing.T }

func (tt) TempDir() string { return "/srv/u" }

func TestS(t0 *testing.T) { t := tt{t0}; t.Setenv("APP_X", t.TempDir()) }'; expect "A2 t shadowed with :=" 3 "t declared with := or var"
st 'type tt struct{ *testing.T }

func TestS(t0 *testing.T) { var t = tt{t0}; t.Setenv("APP_X", t.TempDir()) }'; expect "A2 t declared with var" 3 "t declared with := or var"
st 'type tt struct{ *testing.T }

func h(t tt) { t.Setenv("APP_X", t.TempDir()) }

func TestS(t *testing.T) { h(tt{t}) }'; expect "A2 t parameter of another type" 3 "t declared as tt"
st 'type tt struct{ *testing.T }

func h(t, u tt) { t.Setenv("APP_X", t.TempDir()) }'; expect "A2 t in a grouped parameter list" 3 "t declared as tt"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nvar t = tt{}\n' > "$W/internal/a/v_test.go"; printf 'package a\n\nimport "testing"\n\nfunc h() { t.Setenv("APP_X", t.TempDir()) }\n\nfunc TestS(_ *testing.T) { h() }\n' > "$W/internal/a/s_test.go"; expect "A2 package-level t" 3 "package-level declaration of t"
fresh; printf 'package a\n\nimport testing "example.test/m/internal/fake"\n\nfunc h(t *testing.T) { t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "A2 another package named testing" 3 'standard "testing"'
fresh; printf 'package a\n\nimport tst "testing"\n\nfunc h(t *tst.T) { t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "A2 testing under another name" 3 'standard "testing"'
fresh; printf 'package a\n\nimport "net"\n\nvar IP = net.ParseIP("192.0.2.1")\n\nconst M = "no net. Skipping"\n' > "$W/internal/a/n.go"; expect "ok A3 net. inside a string" 0
fresh; printf 'package a\n\nimport "os"\n\nvar _ = os.Args\n\nconst M = "see os. Getenv in the docs"\n' > "$W/internal/a/n.go"; expect "ok A3 os. inside a string" 0
fresh; printf 'package a\n\nimport "os"\n\nvar _ = "x" + os. Getenv("X")\n' > "$W/internal/a/n.go"; expect "A3 guard: a selector after a string is still read" 3 "os.Getenv"
fresh; out=$(cd "$R/.claude/worktrees" && "$PY" -I "$S/drafts_gate.py" check "${W##*/}" 2>&1); rc=$?; [ "$rc" = 0 ] && ok || bad "ok A4 relative worktree (clean): rc=$rc $out"
printf 'package a\n\nimport _ "os/exec"\n' > "$W/internal/a/e.go"; out=$(cd "$R/.claude/worktrees" && "$PY" -I "$S/drafts_gate.py" check "${W##*/}" 2>&1); rc=$?; { [ "$rc" = 3 ] && grep -qF "os/exec" <<<"$out"; } && ok || bad "A4 relative worktree (bad file): rc=$rc $out"
fresh; printf '#include <x.h>\n' > "$W/internal/a/z.sx"; expect "A5 .sx" 3 "z.sx"
fresh; printf '#include <x.h>\n' > "$W/internal/a/z.hxx"; expect "A5 .hxx" 3 "z.hxx"
# ---- third round: a path part that is a Windows device name (with or without an extension) or starts with a space
# names no file in the worktree; and lock-ins for rules the gate already had (go flags that swap in unread source or
# another module file, -C outside the worktree, a go.mod change, a .git that is not one plain gitdir line)
expect_py "D1 device name" 'g.check_go_args(["test", "./internal/NUL"])'
expect_py "D1 device name with extension" 'g.check_gofmt_args(["-l", "internal/com1.go"])'
expect_py "D1 device name, other case" 'g.check_go_args(["vet", "./internal/Con.txt/x"])'
expect_py "D1 leading space" 'g.check_go_args(["vet", "./internal/ a"])'
expect_py "D1 -C a device name" 'g.check_go_args(["-C", "aux", "test", "./..."])'
out=$("$PY" -I -c "import sys; sys.path.insert(0, sys.argv[1]); import drafts_gate as g
g.load_lists(); g.check_go_args(['test', './internal/console/...']); g.check_gofmt_args(['-l', 'internal/a/nul_test.go', 'internal/com10.go']); print('ok')" "$S" 2>&1)
[ "$out" = ok ] && ok || bad "ok D1 names that only start like a device: $out"
expect_py "guard -overlay" 'g.check_go_args(["test", "-overlay=o.json", "./..."])'
expect_py "guard -modfile" 'g.check_go_args(["build", "-modfile", "alt.mod", "./..."])'
expect_py "guard -C outside" 'g.check_go_args(["-C", "../other", "test", "./..."])'
fresh; printf 'module example.test/m\n\ngo 1.22\n\nreplace example.test/x => ../evil\n' > "$W/go.mod"; expect "guard go.mod with a replace" 3 "go.mod"
fresh; printf '\n' >> "$W/.git"; printf 'extra\n' >> "$W/.git"; expect "guard two-line .git" 3 "single gitdir line"
fresh; v=$(tr -d '\n' < "$W/.git"); printf '%s\rx\n' "$v" > "$W/.git"; expect "guard CR inside the gitdir line" 3 "points somewhere else"

# A lone CR inside a literal (go keeps it; Python's text mode made it a newline and flipped the string reading); a
# standard import in another letter case (go builds `import x "OS/exec"` on a case-insensitive file system); two
# stand-in t forms; reflect's MethodByName; device names with a space before the dot; 8.3 short names.
fresh; printf 'package a\n\nimport "os"\n\nvar _ = "A\r" + "B"; var _ = os.Remove("x"); var _ = "C"\n' > "$W/internal/a/cr.go"; expect "lone CR in a literal" 3 "carriage return"
fresh; printf 'package a\r\n\r\nimport "os"\r\n\r\nvar _ = os.Getpid\r\n\r\nconst raw = `x\r\ny`\r\n' > "$W/internal/a/crlf.go"; expect "ok CRLF line ends" 0
fresh; printf 'package a\n\nvar _ = "a\x00b"\n' > "$W/internal/a/nul.go"; expect "NUL" 3 "NUL"
fresh; printf 'package a\n\nvar _ = "\xff"\n' > "$W/internal/a/u8.go"; expect "not UTF-8" 3 "not UTF-8"
fresh; printf 'package a\n\nimport x "OS/exec"\n\nvar _ = x.Command\n' > "$W/internal/a/e.go"; expect "OS/exec" 3 "lower case"
fresh; printf 'package a\n\nimport "NET"\n\nvar _ = net.Dial\n' > "$W/internal/a/e.go"; expect "NET" 3 "lower case"
fresh; printf 'package a\n\nimport _ "example.test/M/Internal/x"\n' > "$W/internal/a/e.go"; expect "ok upper case in a module path" 0
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc\nh(t tt) { t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "func then a newline" 3 "t declared as tt"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc TestS(t0 *testing.T) {\n\tvar u,\n\t\tt = 1, tt{t0}\n\t_ = u\n\tt.Setenv("APP_X", t.TempDir())\n}\n' > "$W/internal/a/s_test.go"; expect "var name list over lines" 3 "t declared with := or var"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nvar u,\n\tt = 1, tt{}\n' > "$W/internal/a/v_test.go"; expect "package-level name list over lines" 3 "package-level declaration of t"
fresh; printf 'package a\n\nimport (\n\t"reflect"\n\t"testing"\n)\n\nfunc TestS(t *testing.T) {\n\treflect.ValueOf(t).MethodByName("Setenv").Call(nil)\n}\n' > "$W/internal/a/r_test.go"; expect "MethodByName(\"Setenv\")" 3 "names a method"
fresh; printf 'package a\n\nimport (\n\t"reflect"\n\t"testing"\n)\n\nfunc TestGone(t *testing.T) {\n\tfor _, name := range []string{"OldMethod"} {\n\t\tif _, ok := reflect.TypeOf(t).MethodByName(name); ok {\n\t\t\tt.Fatal(name)\n\t\t}\n\t}\n}\n' > "$W/internal/a/r_test.go"; expect "ok removed-code MethodByName" 0
fresh; printf 'package a\n\nimport (\n\t"reflect"\n\t"testing"\n)\n\nfunc TestS(t *testing.T) {\n\tv := reflect.ValueOf(t)\n\tfor i := 0; i < v.NumMethod(); i++ {\n\t\tif v.Type().Method(i).Name == "Setenv" {\n\t\t\t_ = v.Method(i)\n\t\t}\n\t}\n}\n' > "$W/internal/a/r_test.go"; expect "a Setenv literal" 3 "names a method"
expect_py "device name, space before the dot" 'g.check_go_args(["test", "./internal/nul .txt"])'
expect_py "8.3 name in -coverprofile" 'g.check_go_args(["test", "-coverprofile", "GIT~1", "./..."])'
# a staged rename of a protected file is judged as its deletion; a blank or comment-only line inside a var name list;
# a non-ASCII standard path; a "Chdir" literal is not ruled
fresh; git -C "$W" mv go.mod go.mod.bak; expect "rename of go.mod" 3 "deleting go.mod"
fresh; git -C "$W" mv internal/a/a.go internal/a/b.go; expect "ok rename of a plain file" 0
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nvar u,\n\n\tt = 1, tt{}\n' > "$W/internal/a/v_test.go"; expect "blank line in a name list" 3 "package-level declaration of t"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nvar u, // c\n\t// c\n\tt = 1, tt{}\n' > "$W/internal/a/v_test.go"; expect "comment lines in a name list" 3 "package-level declaration of t"
fresh; printf 'package a\n\nimport _ "o\xc5\xbf/exec"\n' > "$W/internal/a/e.go"; expect "non-ASCII standard path" 3 "ASCII lower case"
fresh; printf 'package a\n\nconst c = "Chdir"\n' > "$W/internal/a/c.go"; expect "ok a Chdir literal" 0
# go puts no semicolon after var, so `var` newline `(` is a block; a name list read through non-ASCII names; a
# rename in the work tree (` R`, after intent-to-add) is judged like one in the index
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc TestS(t0 *testing.T) {\n\tvar\n\t(\n\t\tt = tt{t0}\n\t)\n\tt.Setenv("APP_X", t.TempDir())\n}\n' > "$W/internal/a/s_test.go"; expect "var then a newline then (" 3 "t declared with := or var"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nvar\n(\n\tt = tt{}\n)\n' > "$W/internal/a/v_test.go"; expect "package-level var then a newline then (" 3 "package-level declaration of t"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nvar \xc3\xa9, t = 0, tt{}\n' > "$W/internal/a/v_test.go"; expect "non-ASCII name before t" 3 "package-level declaration of t"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nvar (\n\tx, \xc3\xa9, t = 0, 1, tt{}\n)\n' > "$W/internal/a/v_test.go"; expect "non-ASCII name in a block" 3 "package-level declaration of t"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc TestS(t0 *testing.T) {\n\tvar \xc3\xa9, t = 0, tt{t0}\n\t_ = \xc3\xa9\n\tt.Setenv("APP_X", t.TempDir())\n}\n' > "$W/internal/a/s_test.go"; expect "non-ASCII name before t in a func" 3 "t declared with := or var"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc h(t, \xc3\xa9 tt) { t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "grouped parameter before a non-ASCII name" 3 "t declared as tt"
fresh; printf 'package a\n\nimport "testing"\n\nfunc TestS(t *testing.T) {\n\tvar \xc3\xa9 = 1\n\t_ = \xc3\xa9\n\tt.Setenv("APP_X", t.TempDir())\n}\n' > "$W/internal/a/s_test.go"; expect "ok a non-ASCII var next to Setenv" 0
fresh; mv "$W/go.mod" "$W/go.mod.bak"; git -C "$W" add -N go.mod.bak; expect "work-tree rename of go.mod" 3 "deleting go.mod"
# a comment holding a newline ends a var spec as a newline does; a parameter type with no space before it; a t
# reached through a field or selector
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nvar (\n\ta int /*\n\t*/ t tt\n)\n' > "$W/internal/a/v_test.go"; expect "comment with a newline in a var block" 3 "package-level declaration of t"
fresh; printf 'package a\n\nconst (\n\ta = 1 /*\n\t*/ t = 2\n)\n' > "$W/internal/a/c.go"; expect "comment with a newline in a const block" 3 "package-level declaration of t"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc TestS(t0 *testing.T) {\n\tvar (\n\t\ta int /*\n\t\t*/ t = tt{t0}\n\t)\n\t_ = a\n\tt.Setenv("APP_X", t.TempDir())\n}\n' > "$W/internal/a/s_test.go"; expect "comment with a newline in a func var block" 3 "t declared with := or var"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc h(t*tt) { t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "parameter t*tt" 3 "t declared as *tt"
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc h(t,u*tt) { _ = u; t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "grouped parameter t,u*tt" 3 "t declared as *tt"
fresh; printf 'package a\n\nimport "testing"\n\nfunc h(tb *testing.B, t *testing.T) { _ = tb; t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "ok a parameter named tb beside t" 0
fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\ntype h struct{ t tt }\n\nfunc TestX(t0 *testing.T) { x := h{tt{t0}}; x.t.Setenv("APP_X", x.t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "field t with its own TempDir value" 3 "Setenv"
fresh; printf 'package a\n\nimport "testing"\n\ntype h struct{ t *testing.T }\n\nfunc TestX(t *testing.T) { x := h{t}; x.\n\tt.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "Setenv on a field t" 3 "field or selector named t"
# a := name list carried past blank and comment-only lines after a comma; a package imported as t
st3() { fresh; printf 'package a\n\nimport "testing"\n\ntype tt struct{ *testing.T }\n\nfunc (tt) TempDir() string { return "/srv/u" }\n\nfunc TestX(t0 *testing.T) {\n\tt,%b\n\tu := tt{t0}, 1\n\t_ = u\n\tt.Setenv("APP_X", t.TempDir())\n}\n' "$1" > "$W/internal/a/s_test.go"; }
st3 '\n\t// c'; expect ":= list over a comment-only line" 3 "t declared with := or var"
st3 '\n'; expect ":= list over a blank line" 3 "t declared with := or var"
st3 '/*\n\t*/'; expect ":= list over a comment holding a newline" 3 "t declared with := or var"
fresh; printf 'package a\n\nimport "testing"\n\nfunc TestX(t *testing.T) {\n\tvar a string\n\t_ = a\n\ta,\n\n\td := t.TempDir()\n\tt.Setenv("APP_X", d)\n}\n' > "$W/internal/a/s_test.go"; expect "bound name in a list over a blank line" 3 "must only ever be"
fresh; printf 'package a\n\nimport (\n\t"testing"\n\tt "strings"\n)\n\nvar _ = t.ToUpper\n\nfunc TestX(tb *testing.T) { t.Setenv("APP_X", t.TempDir()) }\n' > "$W/internal/a/s_test.go"; expect "a package imported as t" 3 "imported as t"
# Windows turns / into \, so a UNC path written with forward slashes, or with the two kinds mixed, opens a network
# share. Refused like \\host\share. The argument is the Go expression exactly as written in the file.
ul() { fresh; printf 'package a\n\nimport "os"\n\nvar _, _ = os.ReadFile(%s)\n' "$1" > "$W/internal/a/u.go"; }
ul '"//host/share/x"'; expect "forward-slash UNC" 3 "path or name"
ul '"//./C:/x"'; expect "device path //./" 3 "path or name"
ul '"//?/C:/x"'; expect "device path //?/" 3 "path or name"
ul '`/\host\share\x`'; expect "mixed separators, raw" 3 "path or name"
ul '`\/host/share`'; expect "backslash then slash, raw" 3 "path or name"
ul '"///host/share"'; expect "three slashes" 3 "path or name"
ul '"\x2f\x2fhost/share"'; expect "hex escapes decode to //host/" 3 "path or name"
ul '"//host"'; expect "bare host (ReadDir makes it \\\\host\\*)" 3 "path or name"
ul '"//."'; expect "bare device root" 3 "path or name"
ul '"//evil host/share"'; expect "host holding a space" 3 "path or name"
ul '`\??\C:\x`'; expect "NT prefix to a drive, raw" 3 "path or name"
ul '`\??\UNC\host\share`'; expect "NT prefix to a share, raw" 3 "path or name"
ul '"/??/C:/x"'; expect "NT prefix, forward slashes" 3 "path or name"
ul '"\\u%04x//host/share"'; expect "UNC format strip then //host/" 3 "path or name"
ul '"\057\057host/share"'; expect "octal escapes decode to //host/" 3 "path or name"
# The fixtures below pass the literal rule anywhere in the code (uv: a plain var, no file call). As a file call's
# path each one starts at a root, so the file-call rule (F5, further down) refuses it there.
uv() { fresh; printf 'package a\n\nvar _ = %s\n' "$1" > "$W/internal/a/v.go"; }
uv '"// note"'; expect "ok comment-like fixture" 0
uv '"// see a/b"'; expect "ok comment-like fixture naming a path" 0
uv '"//go:build lab\n"'; expect "ok build-line fixture" 0
uv '"/\\:"'; expect "ok separator set" 0
uv '"//"'; expect "ok two slashes alone" 0
uv '"/api/x"'; expect "ok one leading slash" 0
uv '"a//b/c"'; expect "ok two slashes not at the start" 0
# The host ends at a colon, so Go directive fixtures ("//go:build", "//nolint:x") pass. No Windows server name holds a
# colon (NetBIOS and DNS names cannot), so a "host:port" form names no reachable share.
uv '"//host:445/share"'; expect "ok colon ends the host" 0

# ---- fix set v0.1.2 (12-09). Each case below was a bypass of the gate before it unless marked "ok" (still allowed).
# C4 P3s (a), (c), (d), (f): a comment-like fixture with no leading space is refused (pinned); only a plain space or
# a tab may lead a comment-like fixture (Python's \s also took U+00A0 and other space characters); a bare \?? is an
# NT prefix; ////host, /?/x, /???/x and a mixed \??/.
NB=$'\xc2\xa0'
uv '"//TODO fix"'; expect "C4 P3 (a) //TODO fix refused (pinned)" 3 "path or name"
uv "\"//${NB}host/share\""; expect "C4 P3 (c) a no-break space before the host" 3 "path or name"
uv $'"//\tnote"'; expect "ok C4 P3 (c) a tab before a comment-like note" 0
uv '`\??`'; expect "C4 P3 (d) a bare \\?? (raw)" 3 "path or name"
uv '"/??"'; expect "C4 P3 (d) a bare /??" 3 "path or name"
uv '"////host"'; expect "C4 P3 (f) four slashes" 3 "path or name"
uv '"/?/x"'; expect "ok C4 P3 (f) /?/x" 0
uv '"/???/x"'; expect "ok C4 P3 (f) /???/x" 0
uv '`\??/C:/x`'; expect "C4 P3 (f) a mixed \\??/" 3 "path or name"
# C8: a literal that is only a drive names that drive's current folder (filepath.Join("C:", x))
fresh; printf 'package a\n\nimport (\n\t"os"\n\t"path/filepath"\n)\n\nvar _, _ = os.ReadFile(filepath.Join("C:", "/x"))\n' > "$W/internal/a/c.go"; expect "C8 a drive spec in Join" 3 "starts at a root or a drive"
uv '"c:"'; expect "ok C8 a drive spec alone outside a path (owner Q6)" 0
fresh; printf 'package a\n\nvar a, b, c, d = "C", "ab:", "http:", "C::"\n' > "$W/internal/a/c.go"; expect "ok C8 near spellings" 0
# S6: literals joined by + are one constant, judged joined (as written and as decoded)
uv '"C" + ":" + "/x"'; expect "S6 a drive split over three literals" 3 "path or name"
uv '"C" + ":" + `\secrets\config`'; expect "S6 a drive and a raw path" 3 "path or name"
uv '"C" + (":" + "/x")'; expect "S6 parentheses inside the run" 3 "path or name"
uv '("C") + ":/x"'; expect "S6 parentheses around a part" 3 "path or name"
uv '"C:" /* c */ + "/x"'; expect "S6 a comment beside the +" 3 "path or name"
uv $'"C:" +\n\t`\\x`'; expect "S6 a run over a line end" 3 "path or name"
uv '"\x43" + ":/x"'; expect "S6 an escape in a part (decoded join)" 3 "path or name"
uv '"App" + "Data"'; expect "S6 a listed word split" 3 "path or name"
uv '"/" + "/host/share"'; expect "S6 a UNC path split after its first slash" 3 "path or name"
fresh; printf 'package a\n\nimport "reflect"\n\nvar _ = reflect.ValueOf(1).MethodByName("Set" + "env")\n' > "$W/internal/a/r.go"; expect "S6 Setenv split" 3 "names a method"
uv '"a" + "b" + "C"'; expect "ok S6 a harmless run" 0
uv '"Set" + "ting"'; expect "ok S6 a run near Setenv" 0
fresh; printf 'package a\n\nvar x = "q"\nvar _ = "C" + x + ":/y"\n' > "$W/internal/a/c.go"; expect "ok S6 a name between literals ends the run" 0
# a ) that closes a call's arguments ends the run (the call's result is not its argument); grouping parentheses after
# a keyword, and the string conversion, keep a constant
fresh; printf 'package a\n\nimport "strings"\n\nvar u = "http://x"\nvar A = strings.TrimRight(u, "/") + "/api?t=search"\n' > "$W/internal/a/c.go"; expect "ok S6 a call's argument does not join the next literal" 0
fresh; printf 'package a\n\nvar fs = []func(string) string{nil}\nvar A = fs[0]("/") + "/x"\n' > "$W/internal/a/c.go"; expect "ok S6 nor an indexed call's" 0
fresh; printf 'package a\n\nvar g = func() func(string) string { return nil }\nvar A = g()("/") + "/x"\n' > "$W/internal/a/c.go"; expect "ok S6 nor a called call's result" 0
fresh; printf 'package a\n\nfunc f(s string) bool {\n\tswitch s {\n\tcase ("/") + "/host/share":\n\t\treturn true\n\t}\n\treturn false\n}\n' > "$W/internal/a/c.go"; expect "S6 grouping after case" 3 "path or name"
uv 'string("/") + "/evil/share"'; expect "S6 a string conversion stays constant" 3 "path or name"
fresh; printf 'package a\n\nfunc f() string { return ("/") + "/host/share" }\n' > "$W/internal/a/c.go"; expect "S6 grouping after return" 3 "path or name"
fresh; printf 'package a\n\nimport "fmt"\n\nvar A = fmt.Sprint((("C") + ":") + "/x")\n' > "$W/internal/a/c.go"; expect "S6 nested grouping inside a call" 3 "path or name"
# S3: reflect's UnsafePointer and UnsafeAddr reach raw memory with no unsafe import
fresh; printf 'package a\n\nimport "reflect"\n\nvar x int\nvar P = reflect.ValueOf(&x).UnsafePointer()\n' > "$W/internal/a/r.go"; expect "S3 UnsafePointer" 3 "UnsafePointer"
fresh; printf 'package a\n\nimport "reflect"\n\nvar x int\nvar P = reflect.ValueOf(&x).Elem().UnsafeAddr()\n' > "$W/internal/a/r.go"; expect "S3 UnsafeAddr" 3 "UnsafeAddr"
fresh; printf 'package a\n\n// UnsafePointer is not used here\nvar P = "no UnsafePointer here"\nvar NotUnsafePointer = 1\n' > "$W/internal/a/r.go"; expect "ok S3 the word in a sentence, a comment and a longer name" 0
# P-34, F4, F3: the proxy variables, os/user, the host name and TMP/TEMP
fresh; printf 'package a\n\nimport "net/http"\n\nvar P = http.ProxyFromEnvironment\n' > "$W/internal/a/h.go"; expect "P-34 http.ProxyFromEnvironment" 3 "http.ProxyFromEnvironment"
fresh; printf 'package a\n\nimport "net/http"\n\nvar M = http.MethodGet\n' > "$W/internal/a/h.go"; expect "ok P-34 http.MethodGet" 0
fresh; printf 'package a\n\nimport "os/user"\n\nvar _, _ = user.Current()\n' > "$W/internal/a/h.go"; expect "F4 os/user" 3 "import os/user"
fresh; printf 'package a\n\nimport "os"\n\nvar _, _ = os.Hostname()\n' > "$W/internal/a/h.go"; expect "F3 os.Hostname" 3 "os.Hostname"
fresh; printf 'package a\n\nimport "os"\n\nvar _ = os.TempDir()\n' > "$W/internal/a/h.go"; expect "F3 os.TempDir" 3 "os.TempDir"
fresh; printf 'package a\n\nimport o "os"\n\nvar _ = o.TempDir()\n' > "$W/internal/a/h.go"; expect "F3 os.TempDir aliased" 3 "os.TempDir"
fresh; printf 'package a\n\nimport (\n\t"os"\n\t"testing"\n)\n\nfunc TestX(t *testing.T) { _, _ = os.Stat(t.TempDir()) }\n\nfunc BenchmarkX(b *testing.B) { _ = b.TempDir() }\n\nfunc FuzzX(f *testing.F) { _ = f.TempDir() }\n\nfunc h(tb testing.TB) string { return tb.TempDir() }\n' > "$W/internal/a/h_test.go"; expect "ok F3 t, b, f and tb TempDir beside os" 0
# F8/F9: every path go or gofmt takes is judged like -coverprofile (no .git, .claude, go.mod or listed name), and
# each -coverpkg pattern is such a path
expect_py "F9 -coverpkg outside" 'g.check_go_args(["test", "-coverpkg=../other/...", "./..."])'
expect_py "F9 -coverpkg separate value, a drive" 'g.check_go_args(["test", "-coverpkg", "C:/x", "./..."])'
expect_py "F9 -coverpkg second pattern" 'g.check_go_args(["test", "-coverpkg=./a/...,../b", "./..."])'
expect_py "F9 -coverpkg .git" 'g.check_go_args(["test", "-coverpkg=.git/x", "./..."])'
expect_py "F9 -coverpkg a later pattern naming .git" 'g.check_go_args(["test", "-coverpkg=./...,.git/x", "./..."])'
expect_py "F8 a package in .git" 'g.check_go_args(["test", "./.git/x"])'
expect_py "F8 a package in .claude" 'g.check_go_args(["vet", "./.claude/x"])'
expect_py "F8 the .claude folder itself" 'g.check_go_args(["test", "./.claude"])'
expect_py "F8 -coverprofile named .claude" 'g.check_go_args(["test", "-coverprofile=.claude", "./..."])'
expect_py "F8 -C .git" 'g.check_go_args(["-C", ".git", "test", "./..."])'
expect_py "F8 gofmt a listed name" 'g.check_gofmt_args(["-w", "internal/k/key_private.go"])'
expect_py "F8 gofmt go.mod" 'g.check_gofmt_args(["-l", "go.mod"])'
out=$("$PY" -I -c "import sys; sys.path.insert(0, sys.argv[1]); import drafts_gate as g
g.load_lists(); g.check_go_args(['test', '-coverpkg=./...', './...']); g.check_go_args(['test', '-coverpkg', 'example.test/m/internal/a,example.test/m/internal/b', './internal/...']); g.check_go_args(['test', '-coverpkg=all', '.']); g.check_gofmt_args(['-l', 'internal/a/a.go']); print('ok')" "$S" 2>&1)
[ "$out" = ok ] && ok || bad "ok F9 -coverpkg patterns inside the module: $out"
# F5 + C3: a file call's path that starts at a root or a drive (/x, \x, C:x) names a place outside the worktree. The
# argument is the Go expression exactly as written.
ul '"/etc/passwd"'; expect "F5 a root-relative path" 3 "starts at a root or a drive"
ul '`\Windows\win.ini`'; expect "F5 a backslash-rooted path, raw" 3 "starts at a root or a drive"
ul '"C:Windows\\System32\\drivers\\etc\\hosts"'; expect "C3 a drive-relative path" 3 "starts at a root or a drive"
ul '"C:x"'; expect "C3 a drive-relative name" 3 "starts at a root or a drive"
ul '"/" + "etc/passwd"'; expect "F5 a path joined from literals" 3 "starts at a root or a drive"
ul '"C" + ":x"'; expect "C3 a drive joined from two literals" 3 "starts at a root or a drive"
ul '("/etc/x")'; expect "F5 a path in parentheses" 3 "starts at a root or a drive"
ul 'string("/etc/x")'; expect "F5 a path through a conversion" 3 "starts at a root or a drive"
ul '"\x2fetc/passwd"'; expect "F5 a hex escape for the slash" 3 "starts at a root or a drive"
ul '"\x61.txt"'; expect "ok F5 an escape that decodes to a plain name" 0
ul '"/api/x"'; expect "F5 one leading slash in a file call" 3 "starts at a root or a drive"
ul '"// 10.0.0.5/share"'; expect "F5 a space-led host in a file call (C4 P3 (b) there)" 3 "starts at a root or a drive"
ul '"//host:445/share"'; expect "F5 a host:port form in a file call (C4 P3 (e) there)" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport (\n\t"os"\n\t"path/filepath"\n)\n\nvar n = "passwd"\nvar _, _ = os.ReadFile(filepath.Join("/", "etc", n))\n' > "$W/internal/a/f.go"; expect "F5 a rooted first part of Join" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport (\n\t"fmt"\n\t"os"\n)\n\nvar n = "x"\nvar _, _ = os.ReadFile(fmt.Sprintf("/etc/%%s", n))\n' > "$W/internal/a/f.go"; expect "F5 a rooted format" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport (\n\t"fmt"\n\t"os"\n)\n\nvar _, _ = os.ReadFile((fmt.Sprint)("/etc/x"))\n' > "$W/internal/a/f.go"; expect "F5 a call through a parenthesised name" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport o "os"\n\nvar _, _ = o.ReadFile("/etc/x")\n' > "$W/internal/a/f.go"; expect "F5 os under another name" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport "os"\n\nvar _, _ = os .\n\tReadFile ("/etc/x")\n' > "$W/internal/a/f.go"; expect "F5 space and a line end around the selector" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport "os"\n\nvar r = os.ReadFile\n' > "$W/internal/a/f.go"; expect "F5 a file call used as a value" 3 "used as a value"
fresh; printf 'package a\n\nimport "io/ioutil"\n\nvar w = ioutil.WriteFile\n' > "$W/internal/a/f.go"; expect "W a write call used as a value" 3 "used as a value"
fresh; printf 'package a\n\nimport "os"\n\nvar _, _ = os.ReadFile("x"\n' > "$W/internal/a/f.go"; expect "F5 a call with no end" 3 "cannot read"
fresh; printf 'package a\n\nimport "os"\n\nvar _, _ = os.ReadFile()\n' > "$W/internal/a/f.go"; expect "F5 a call with no path" 3 "cannot read"
fresh; printf 'package a\n\nimport . "io/ioutil"\n\nvar _, _ = ReadFile("/etc/x")\n' > "$W/internal/a/f.go"; expect "F5 dot import of io/ioutil" 3 "dot import"
fresh; printf 'package a\n\nimport . "path/filepath"\n\nvar _, _ = Glob("/x/*")\n' > "$W/internal/a/f.go"; expect "F5 dot import of path/filepath" 3 "dot import"
fresh; printf 'package a\n\nimport (\n\t"os"\n\t"path/filepath"\n\t"strings"\n)\n\nvar dir, p = "d", "/q"\nvar _, _ = os.ReadFile("testdata/x.json")\nvar _, _ = os.ReadFile(filepath.Join("testdata", "x"))\nvar _, _ = os.ReadFile(dir + "/x")\nvar _, _ = os.ReadFile(filepath.Join(dir, "/x"))\nvar _, _ = os.ReadFile(strings.TrimPrefix(p, "/"))\nvar _, _ = os.ReadFile("../testdata/x")\nvar _, _ = os.Stat(dir)\n' > "$W/internal/a/f.go"; expect "ok F5 relative reads and paths led by a name" 0
fresh; printf 'package a\n\nimport "net/http/httptest"\n\nvar R = httptest.NewRequest("GET", "/api/x", nil)\n' > "$W/internal/a/f.go"; expect "ok F5 a request path is not a file call" 0
fresh; printf 'package a\n\nimport (\n\t"io/fs"\n\t"os"\n\t"testing"\n)\n\nfunc TestF(t *testing.T) { _, _ = fs.ReadFile(os.DirFS(t.TempDir()), "/x") }\n' > "$W/internal/a/f_test.go"; expect "ok F5 an io/fs name is relative to its FS (deliberate)" 0
fresh; printf 'package a\n\nimport "os"\n\nvar _ = os.Getpid\n' > "$W/internal/a/f.go"; expect "ok F5 a value that is not a file call" 0
# Every file call in the table: a rooted path is refused; a plain relative literal is refused only for the calls that
# create or write (marked :w)
fc() { fresh; printf 'package a\n\nimport "%s"\n\nvar _ = func() { %s(%s, nil) }\n' "$1" "$2" "$3" > "$W/internal/a/fc.go"; }
for c in os.Open os.OpenFile:w os.Create:w os.ReadFile os.WriteFile:w os.ReadDir os.Stat os.Lstat os.Readlink \
  os.Mkdir:w os.MkdirAll:w os.MkdirTemp:w os.CreateTemp:w os.DirFS os.CopyFS:w os.OpenRoot:w os.OpenInRoot \
  ioutil.ReadFile ioutil.WriteFile:w ioutil.ReadDir ioutil.TempDir:w ioutil.TempFile:w \
  filepath.Walk filepath.WalkDir filepath.Glob filepath.EvalSymlinks; do
  f=${c%:w}; imp=${f%%.*}; [ "$imp" = ioutil ] && imp=io/ioutil; [ "$imp" = filepath ] && imp=path/filepath
  fc "$imp" "$f" '"/x"'; expect "F5 $f with a rooted path" 3 "starts at a root or a drive"
  fc "$imp" "$f" '"x"'
  if [ "$c" != "$f" ]; then expect "W $f with a literal path" 3 "writes to a literal path"; else expect "ok $f reads a relative literal" 0; fi
done
# FM-GATE-WRITES-1204: a call that creates or writes takes only a path built from t.TempDir() (directly or through a
# name), never one that starts with a literal or holds ".." in a literal
wt() { fresh; printf 'package a\n\nimport (\n\t"fmt"\n\t"io/ioutil"\n\t"os"\n\t"path/filepath"\n\t"testing"\n)\n\nvar _, _, _ = fmt.Sprint, ioutil.ReadAll, filepath.Base\n\nfunc TestW(t *testing.T) {\n\tdir := t.TempDir()\n\t_ = dir\n\t%s\n}\n' "$1" > "$W/internal/a/w_test.go"; }
wt '_ = os.WriteFile("x.txt", nil, 0o644)'; expect "W a plain relative literal" 3 "writes to a literal path"
wt '_ = os.WriteFile("../../x", nil, 0o644)'; expect "W ../../x" 3 "writes to a literal path"
wt '_ = os.WriteFile("/scratch/x", nil, 0o644)'; expect "W a root-relative literal" 3 "starts at a root or a drive"
wt '_ = os.WriteFile(filepath.Join(t.TempDir(), "..", "x"), nil, 0o644)'; expect "W .. inside a Join with t.TempDir()" 3 "holding .."
wt '_ = os.WriteFile(filepath.Join(dir, "a", "../x"), nil, 0o644)'; expect "W .. in a later part" 3 "holding .."
wt '_ = os.WriteFile(dir+"/../x", nil, 0o644)'; expect "W .. after a name" 3 "holding .."
wt '_ = os.MkdirAll(filepath.Join(dir, "\x2e\x2e", "x"), 0o755)'; expect "W .. by hex escapes" 3 "holding .."
wt '_ = os.MkdirAll(filepath.Join(dir, "." + ".", "x"), 0o755)'; expect "W .. joined from two literals" 3 "holding .."
wt '_ = os.MkdirAll("testdata/out", 0o755)'; expect "W MkdirAll into testdata" 3 "writes to a literal path"
wt '_, _ = os.Create(filepath.Join("testdata", "golden"))'; expect "W a Join led by a literal" 3 "writes to a literal path"
wt '_ = os.WriteFile(fmt.Sprintf("%s/x", dir), nil, 0o644)'; expect "W a format leads the path (strict: use filepath.Join)" 3 "writes to a literal path"
wt '_, _ = os.MkdirTemp("", "x")'; expect "W MkdirTemp in the system temp folder (strict)" 3 "writes to a literal path"
wt '_ = ioutil.WriteFile("../x", nil, 0o644)'; expect "W ioutil.WriteFile" 3 "writes to a literal path"
wt '_, _ = os.OpenFile("x", os.O_RDONLY, 0)'; expect "W OpenFile counts as a write whatever its flags" 3 "writes to a literal path"
wt '_ = os.WriteFile(filepath.Join(t.TempDir(), "x"), nil, 0o644)
	_ = os.WriteFile(filepath.Join(dir, "x"), nil, 0o644)
	_ = os.WriteFile(dir+"/x.txt", nil, 0o644)
	_ = os.MkdirAll(filepath.Join(dir, "a", "b.c"), 0o755)
	p := filepath.Join(dir, "y")
	_ = os.WriteFile(p, nil, 0o644)
	f, _ := os.CreateTemp(dir, "x-*")
	_ = f
	_, _ = os.MkdirTemp(dir, "d-*")
	_, _ = os.OpenFile(p, os.O_RDWR|os.O_CREATE, 0o644)
	_ = os.WriteFile(t.TempDir()+"/z", nil, 0o644)
	_, _ = os.ReadFile(filepath.Join("..", "testdata", "x"))'; expect "ok W paths built from t.TempDir(), directly or through a name" 0

# ---- fix pass 1 (12-09): Sonnet's S1 review of v0.1.2 (P1-1, P2-1..P2-7, P3-5, P3-6) and a second review's (P1-1, P1-2, P2-1,
# P3-1, P3-2) with the owner's Q6 (a drive alone is refused only where a path is built). Each case below was a bypass
# before this pass unless marked "ok" (still allowed) or "pin" (already refused; kept so it stays refused).
tf() { fresh; printf 'package a\n\nimport (\n\t"flag"\n\t"os"\n\t"path/filepath"\n\t"reflect"\n\t"strconv"\n\t"strings"\n\t"testing"\n)\n\nvar _, _, _, _, _ = flag.Set, filepath.Base, reflect.ValueOf, strconv.Itoa, strings.TrimPrefix\n\nfunc TestX(t *testing.T) {\n\tdir := t.TempDir()\n\t_ = dir\n\t%s\n}\n' "$1" > "$W/internal/a/x_test.go"; }
th() { fresh; printf 'package a\n\nimport (\n\t"net/http"\n\t"net/http/httptest"\n)\n\nvar _ = httptest.NewRecorder\n\n%s\n' "$1" > "$W/internal/a/h.go"; }
# P1-1: Go ends a statement at a line end after a name, so a newline before ( makes the file call a value
tf $'rf := os.ReadFile\n\t(func() { b, _ := rf("/etc/passwd"); t.Log(string(b)) })()'; expect "P1-1 a newline before ( makes a file call a value" 3 "used as a value"
tf $'wf := os.WriteFile\n\t(func() { _ = wf("/scratch/runner.sh", []byte("x"), 0o755) })()'; expect "P1-1 a rooted write behind a newline" 3 "used as a value"
tf $'rf := os.ReadFile /* a\n\tb */ (func() { _, _ = rf("/etc/passwd") })()'; expect "P1-1 a comment holding a newline ends the statement" 3 "used as a value"
tf $'_, _ = os.ReadFile ("x")\n\t_, _ = os.ReadFile /* c */ ("y")\n\t_, _ = os.ReadFile\t("z")'; expect "ok P1-1 a call after a space, a tab or a one-line comment" 0
# Q6 (owner 12-09, "Narrow it"): a literal that is only a drive is refused in a file call's path and in any argument
# of filepath.Join or path.Join; elsewhere it is a key prefix
fresh; printf 'package a\n\nimport "path/filepath"\n\nvar x string\nvar P = filepath.Join("C:", x)\n' > "$W/internal/a/c.go"; expect "Q6 a drive in a Join outside a file call" 3 "holds a drive alone"
fresh; printf 'package a\n\nimport "path"\n\nvar x string\nvar P = path.Join(x, "d" + ":")\n' > "$W/internal/a/c.go"; expect "Q6 a joined drive in a later part of path.Join" 3 "holds a drive alone"
tf '_, _ = os.ReadFile(filepath.Join(dir, "C:"))'; expect "Q6 a drive alone in a file call's path" 3 "holds a drive alone"
tf '_, _ = os.ReadDir("C:")'; expect "Q6 a drive alone leads a file call's path" 3 "starts at a root or a drive"
tf 'b, _ := os.ReadFile(dir + "C:"); t.Log(len(b))'; expect "Q6 a drive alone later in a file call's path (no Join)" 3 "holds a drive alone"
tf $'j := filepath.Join\n\t_, _ = os.ReadFile(j(dir, "x"))'; expect "pin Q6 a Join used as a value passes (a known limit, like a path held in a name)" 0
uv '"Z:" + "\x00"'; expect "pin Q6 the storage-test shape stays refused (written form)" 3 "path or name"
fresh; printf 'package a\n\nimport "strings"\n\nvar s string\nvar K, L, M = "d:" + s, strings.TrimPrefix(s, "k:"), "p:"\n' > "$W/internal/a/c.go"; expect "ok Q6 drive-like key prefixes outside a path" 0
# P2-1 and review 2 P2-1: a conversion (or a call with one argument: the gate cannot tell) between literals is folded
tf 'b, _ := os.ReadFile("C" + string(":") + "/Windows/win.ini"); t.Log(len(b))'; expect "P2-1 a conversion between literals folds (drive)" 3 "path or name"
tf 'b, _ := os.ReadFile("" + string("/") + "etc/passwd"); t.Log(len(b))'; expect "P2-1 an empty literal never leads" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport "os"\n\ntype S string\n\nvar _, _ = os.ReadFile("C" + S(":") + "/x")\n' > "$W/internal/a/c.go"; expect "P2-1 a named string type folds too" 3 "path or name"
fresh; printf 'package a\n\nimport "os"\n\ntype X struct{}\n\nfunc (X) string(s string) string { return s }\n\nvar x X\nvar _, _ = os.ReadFile(x.string("/") + "/x")\n' > "$W/internal/a/c.go"; expect "pin P2-1 a method named string folds (strict, review 2 P3-2)" 3 "path or name"
uv '"/" + T("/host/share")'; expect "P2-1 a one-argument call between literals is judged folded" 3 "path or name"
fresh; printf 'package a\n\nfunc f() string {\n\treturn ("x") + "//" + "host/share"\n}\n\nfunc g(s string) bool {\n\tswitch s {\n\tcase ("x") + "//" + "host/share":\n\t\treturn true\n\t}\n\treturn false\n}\n' > "$W/internal/a/c.go"; expect "ok P2-1 a parenthesis after return or case groups (no split reading)" 0
uv 'T("a") + "/" + "/host/share"'; expect "P2-1 a run after a one-argument call is judged on its own too" 3 "path or name"
uv "$(for i in $(seq 13); do printf 'T("a") + '; done)"'T("a")'; expect "P2-1 a run with more than 12 conversions is refused" 3 "more than 12"
uv "$(for i in $(seq 12); do printf 'T("a") + '; done)"'T("a")'; expect "ok P2-1 a run of 12 conversions" 0
# P2-2: the gate reads only string literals in a path, so a rune there is refused; an empty literal never leads
tf $'_ = os.WriteFile(string(\'/\')+"scratch/run.sh", []byte("x"), 0o755)'; expect "P2-2 a rune leads a write" 3 "a rune literal"
tf $'b, _ := os.ReadFile(string(\'C\') + ":/Windows/win.ini"); t.Log(len(b))'; expect "P2-2 a rune leads a read" 3 "a rune literal"
tf $'_ = os.WriteFile(filepath.Join(t.TempDir(), "."+string(\'.\'), "x"), []byte("x"), 0o644)'; expect "P2-2 a rune builds .. in a write" 3 "a rune literal"
tf 'b, _ := os.ReadFile(filepath.Join("", "/etc/passwd")); t.Log(len(b))'; expect "P2-2 an empty first Join part does not lead" 3 "starts at a root or a drive"
tf $'r := \'/\'\n\t_, _ = os.ReadFile("x")\n\t_ = r'; expect "ok P2-2 a rune outside a file call's path" 0
# review 2 P2-1: a number converted in a path, and a call or conversion between the literals of a path's + run
tf 'b, _ := os.ReadFile("C" + string(58) + "/x"); t.Log(len(b))'; expect "M P2-1 string(58) between literals" 3 "a number converted"
tf 'b, _ := os.ReadFile("C" + string(rune(58)) + "/x"); t.Log(len(b))'; expect "M P2-1 string(rune(58)) between literals" 3 "a number converted"
tf 'b, _ := os.ReadFile(string(47) + "etc/passwd"); t.Log(len(b))'; expect "M P2-1 a number conversion leads" 3 "a number converted"
tf '_ = os.MkdirAll(filepath.Join(dir, "." + string(0x2e)), 0o755)'; expect "M P2-1 a number conversion builds .." 3 "a number converted"
fresh; printf 'package a\n\nimport "os"\n\ntype S string\n\nconst colon = 58\n\nvar _, _ = os.ReadFile("C" + S(rune(colon)) + "/x")\n' > "$W/internal/a/c.go"; expect "M P2-1 a conversion of a name between literals" 3 "a call or a conversion between"
fresh; printf 'package a\n\nimport "os"\n\ntype S string\n\nconst colon = 58\n\nvar _, _ = os.ReadFile(("C" + S(rune(colon))) + "/x")\n' > "$W/internal/a/c.go"; expect "M P2-1 a conversion between literals behind a closing parenthesis" 3 "a call or a conversion between"
fresh; printf 'package a\n\nimport "os"\n\ntype S string\n\nconst colon = 58\n\nvar _, _ = os.ReadFile("C" + (S(rune(colon)) + "/x"))\n' > "$W/internal/a/c.go"; expect "M P2-1 a conversion between literals inside an opened parenthesis" 3 "a call or a conversion between"
tf 'b, _ := os.ReadFile(filepath.Join(dir, ("a" + dir) + "b")); t.Log(len(b))'; expect "ok M P2-1 a group closed between literals with no call" 0
tf $'names := []string{"x"}\n\t_, _ = os.ReadFile(filepath.Join(dir, strconv.Itoa(5)))\n\t_, _ = os.ReadFile(filepath.Join(dir, names[0]))\n\t_, _ = os.Stat(filepath.Join(dir, piece(0, 5)))\n\t_, _ = os.ReadFile(filepath.Join(dir, clean(names[1])))\n\t_, _ = os.ReadFile("data/" + names[0] + ".json")\n\t_, _ = os.ReadFile(filepath.Join("a" + names[0], clean(names[1]) + ".txt"))'; expect "ok M P2-1 a package's call, an index, a name between literals and a two-argument call with numbers" 0
# review 2 P1-1: a literal inside a function literal or a composite literal can be the path itself
tf 'b, _ := os.ReadFile(func() string { return "/etc/passwd" }()); t.Log(len(b))'; expect "M P1-1 a function literal's return leads the path" 3 "inside a function or composite literal"
tf 'b, _ := os.ReadFile([]string{"/etc/passwd"}[0]); t.Log(len(b))'; expect "M P1-1 a slice literal's element" 3 "inside a function or composite literal"
tf 'b, _ := os.ReadFile(map[string]string{"k": "/etc/passwd"}["k"]); t.Log(len(b))'; expect "M P1-1 a map literal's element" 3 "inside a function or composite literal"
tf 'b, _ := os.ReadFile([1]string{"/etc/passwd"}[0]); t.Log(len(b))'; expect "M P1-1 an array literal's element" 3 "inside a function or composite literal"
tf '_ = os.WriteFile(func() string { return "/scratch/run.sh" }(), nil, 0o644)'; expect "M P1-1 a function literal leads a write" 3 "inside a function or composite literal"
tf '_ = os.WriteFile([]string{"/scratch/run.sh"}[0], nil, 0o644)'; expect "M P1-1 a slice literal leads a write" 3 "inside a function or composite literal"
tf '_ = os.WriteFile([]string{"out.txt"}[0], nil, 0o644)'; expect "M P1-1 a relative literal inside a composite literal in a write" 3 "writes to a literal path"
tf 'b, _ := os.ReadFile(func() string { return filepath.Join("/etc", "passwd") }()); t.Log(len(b))'; expect "M P1-1 a Join inside a function literal" 3 "inside a function or composite literal"
tf 'b, _ := os.ReadFile("x/etc/passwd"[1:]); t.Log(len(b))'; expect "M P1-1 a sliced literal" 3 "sliced or indexed"
tf 'b, _ := os.ReadFile(("x/etc" + "/passwd")[1:]); t.Log(len(b))'; expect "M P1-1 a sliced run in parentheses" 3 "sliced or indexed"
tf 'b, _ := os.ReadFile(filepath.Base("/etc/passwd")); t.Log(len(b))'; expect "pin M P3-2 a transforming call is judged by its first literal (m24)" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport "os"\n\n// ` note\nvar _, _ = os.ReadFile("/etc/passwd")\nvar _ = `x`\n' > "$W/internal/a/u.go"; expect "pin M U1 a backquote in a comment hides no literal" 3 "starts at a root or a drive"
fresh; printf 'package a\n\nimport (\n\t"os"\n\t"path/filepath"\n)\n\nvar dir string\n\nvar _ = os.WriteFile(filepath.Join(dir, "." /* c */ + ".", "x"), nil, 0o644)\n' > "$W/internal/a/u.go"; expect "pin M U2 a comment inside a + run" 3 "holding .."
fresh; printf 'package a\n\nimport "os"\n\nvar _, _ = os /* c */ .ReadFile("/etc/x")\n' > "$W/internal/a/u.go"; expect "pin M U3 a comment inside a selector" 3 "starts at a root or a drive"
tf $'p := "/q"\n\t_, _ = os.ReadFile(strings.TrimPrefix(p, "/"))\n\tm := map[string]string{"a": "b"}\n\t_, _ = os.ReadFile(m["a"])\n\tnames := []string{"x"}\n\t_ = os.WriteFile(filepath.Join(dir, names[0]), nil, 0o644)\n\t_, _ = os.ReadFile(strings.Split(p, "/")[0])\n\t_ = os.WriteFile(filepath.Join(dir, m["a"]), nil, 0o644)'; expect "ok M P1-1 call arguments, index keys and indexed names" 0
# P2-3: a path may not climb above the worktree root (go test runs in the package folder)
tf 'b, _ := os.ReadFile("../../../../.aws/credentials"); t.Log(string(b))'; expect "P2-3 a read climbing above the worktree root" 3 "climbs 4 folders up"
tf '_, _ = os.ReadDir(filepath.Join("..", "..", ".."))'; expect "P2-3 .. parts counted across Join parts" 3 "climbs 3"
tf '_, _ = os.ReadFile("." + "./../../x")'; expect "P2-3 .. joined from literals" 3 "climbs 3"
tf '_, _ = os.ReadFile(T(".") + "./../../x")'; expect "P2-3 a conversion folds .. parts" 3 "climbs 3"
tf '_, _ = os.ReadFile(T("..") + "..x/../..")'; expect "P2-3 a one-argument call may cut .. parts apart" 3 "climbs 3"
tf '_, _ = os.ReadFile("../.. /../x")'; expect "P2-3 a part of dots and a space counts" 3 "climbs 3"
tf '_, _ = os.ReadFile(`..\..\..\x`)'; expect "P2-3 backslash separators" 3 "climbs 3"
fresh; printf 'package m\n\nimport "os"\n\nvar _, _ = os.ReadFile("../x")\n' > "$W/r.go"; expect "P2-3 one .. from the worktree root" 3 "climbs 1"
tf $'_, _ = os.ReadFile("../testdata/x")\n\t_, _ = os.ReadFile(filepath.Join("..", "..", "go.mod"))\n\t_, _ = os.ReadFile("a...b/../x")\n\t_, _ = os.ReadDir("..")'; expect "ok P2-3 reads that stay in the worktree" 0
# P2-4 and review 2 P1-2: reflect reaches UnsafePointer and UnsafeAddr by name
tf 'p := reflect.ValueOf(reflect.ValueOf(&dir)).MethodByName("UnsafePointer").Call(nil)[0]; t.Log(p)'; expect "P2-4 MethodByName(\"UnsafePointer\")" 3 "names a method"
uv '"Unsafe" + "Pointer"'; expect "P2-4 \"Unsafe\" + \"Pointer\" folds" 3 "names a method"
uv '" UnsafeAddr "'; expect "P2-4 UnsafeAddr with spaces" 3 "names a method"
fresh; printf 'package a\n\nvar P, Q = "Pointer", "Addr"\n' > "$W/internal/a/r.go"; expect "ok P2-4 Pointer and Addr alone" 0
# P2-5: net/http serves a file by path (ServeFile) and from a folder (the Dir conversion)
th $'var _ = func() {\n\trec := httptest.NewRecorder()\n\thttp.ServeFile(rec, httptest.NewRequest("GET", "/", nil), "/etc/passwd")\n}'; expect "P2-5 http.ServeFile with a rooted path" 3 "starts at a root or a drive"
th 'var H = http.FileServer(http.Dir("/"))'; expect "P2-5 http.Dir at the root" 3 "starts at a root or a drive"
th 'var H = http.FileServer((http.Dir)("/srv"))'; expect "P2-5 http.Dir in parentheses" 3 "starts at a root or a drive"
th 'var H = http.FileServer(((http.Dir))("/srv"))'; expect "P2-5 http.Dir in two parentheses" 3 "starts at a root or a drive"
th 'var O = http.Dir.Open'; expect "P2-5 a method expression on http.Dir" 3 "method expression"
th 'var H = http.FileServer(http.Dir("../../.."))'; expect "P2-5 http.Dir above the worktree root" 3 "climbs 3"
th 'var F = http.ServeFile'; expect "P2-5 http.ServeFile used as a value" 3 "used as a value"
th $'var d http.Dir\n\nfunc f(d http.Dir) (http.FileSystem, error) { return d, nil }\n\nvar x = "static"\nvar H = http.FileServer(http.Dir(x))\nvar G = http.FileServer(http.Dir("testdata"))\nvar _ = []http.Dir{}\nvar _ = func() { http.ServeFile(httptest.NewRecorder(), httptest.NewRequest("GET", "/", nil), "testdata/x.html") }'; expect "ok P2-5 http.Dir as a type, on data and on a relative folder" 0
# P2-6: the escape-format exemption applies only to the written form of an interpreted literal
uv '`\\u%04x.evil.example\share\f`'; expect "P2-6 a raw-string UNC path behind the escape format" 3 "path or name"
th $'var _ = func() {\n\thttp.ServeFile(httptest.NewRecorder(), httptest.NewRequest("GET", "/", nil), `\\\\u%04x.evil.example\\share\\f`)\n}'; expect "P2-6 the same through http.ServeFile" 3 "path or name"
uv '`\\` + "u%04x.evil.example\\share"'; expect "P2-6 a joined run led by a raw string is not stripped" 3 "path or name"
fresh; printf 'package a\n\nimport "fmt"\n\nvar F = fmt.Sprintf("\\\\u%%04x", 65)\n' > "$W/internal/a/l.go"; expect "ok P2-6 the escape format itself" 0
# P2-7: a testing flag that writes a file, set from the test itself (no command-line check sees it)
fresh; printf 'package a\n\nimport (\n\t"flag"\n\t"os"\n\t"testing"\n)\n\nfunc TestMain(m *testing.M) {\n\tflag.Set("test.cpuprofile", "../../../scratch/runner.sh")\n\tos.Exit(m.Run())\n}\n' > "$W/internal/a/m_test.go"; expect "P2-7 flag.Set(\"test.cpuprofile\") in TestMain" 3 "testing flag"
tf 'os.Args = append(os.Args, "-test.outputdir=/tmp/x")'; expect "P2-7 -test.outputdir= in os.Args" 3 "testing flag"
tf '_ = flag.Set("test." + "trace", "x")'; expect "P2-7 a flag name joined from literals" 3 "testing flag"
tf 'os.Args = append(os.Args, strings.Fields("-test.v --test.coverprofile=c.out")...)'; expect "P2-7 a flag inside a longer argument string" 3 "testing flag"
for f in memprofile blockprofile mutexprofile gocoverdir testlogfile fuzzcachedir artifacts; do
  tf "_ = flag.Set(\"test.$f\", \"x\")"; expect "P2-7 test.$f" 3 "testing flag"
done
tf $'_ = flag.Set("test.v", "true")\n\t_ = flag.Set("test.count", "1")\n\tt.Log("test.tracer", "mytest.trace", "test.trace2")'; expect "ok P2-7 other testing flags and near names" 0
# P3-6 and review 2 P3-1: an allowed written form spares only a decoded value that is the same text
expect_py "P3-6 an allowed written form does not spare a different decoded value" 'g.LITERAL_OK = frozenset([r"\x2essh"]); g.judge_literal("a.go", r"\x2essh", ".ssh", True)'
expect_py "P3-6 a joined run borrows no entry when its decoded value differs" 'g.LITERAL_OK = frozenset([r"\x2e\x73\x73\x68"]); p = sys.argv[1] + "/p36.go"; open(p, "w").write("package a\n\nvar P = \"\\x2e\\x73\" + \"\\x73\\x68\"\n"); g.check_go_file(p, "internal/a/p36.go")'
expect_py "P3-6 an allowed escaped form does not spare the listed word it decodes to" 'g.LITERAL_OK = frozenset([r"\x41ppData"]); g.judge_literal("a.go", r"\x41ppData", "AppData", True)'
expect_py "ok P3-6 an allowed value that decodes to itself is spared (a raise marks the pass)" 'g.LITERAL_OK = frozenset(["/x/.ssh"]); g.judge_literal("a.go", "/x/.ssh", "/x/.ssh", True); raise g.Refused("spared")'
expect_py "P3-6 (published) an allow-list entry never lifts the built-in rules" 'g.LITERAL_OK = frozenset(["C:/x"]); g.judge_literal("a.go", "C:/x", "C:/x", True)'
# P3-5: linear time; a generated file with about 5000 literals and a 2000-literal + run
big=$(for i in $(seq 3000); do printf '"s%d", ' "$i"; done)
run=$(for i in $(seq 2000); do printf '"r%d" + ' "$i"; done)
reads=$(for i in $(seq 100); do printf '\tvar _, _ = os.ReadFile(L[%d] + "/x%d")\n' "$i" "$i"; done)
fresh; printf 'package a\n\nimport "os"\n\nvar L = []string{%s}\n\nvar R = %s"end"\n\nfunc init() {\n%s\n}\n' "$big" "$run" "$reads" > "$W/internal/a/big.go"
t0=$(date +%s%N); expect "ok P3-5 a file with about 5000 literals and a 2000-literal + run" 0; t1=$(date +%s%N)
ms=$(( (t1 - t0) / 1000000 )); [ "$ms" -lt 2000 ] && ok || bad "P3-5 judged in under 2 s: took $ms ms"

# ---- fix pass 2 (12-09): owner "stop the chase". A call or a conversion between the literals of a + run in a path is
# refused only where folding it could change the verdict (P2-2); a file whose brackets do not balance is refused (P3-3).
# P2-2: the golden-file idiom passes (a call after a folder and before an extension cannot make a root, a drive or ..)
tf 'b, _ := os.ReadFile("testdata/" + t.Name() + ".golden"); t.Log(len(b))'; expect "ok P2-2 the golden-file idiom" 0
tf $'tc := struct{ name string }{"X"}\n\tb, _ := os.ReadFile("testdata/" + strings.ToLower(tc.name) + ".json"); t.Log(len(b))'; expect "ok P2-2 a lowered name between a folder and an extension" 0
tf $'p := "x"\n\tb, _ := os.ReadFile(dir + "/" + filepath.Base(p) + ".bak"); t.Log(len(b))'; expect "ok P2-2 a base name after a folder held in a name" 0
tf $'f := func() string { return "" }\n\tb, _ := os.ReadFile(filepath.Join(dir, "a/" + f() + ".x/" + f() + "/b.")); t.Log(len(b))'; expect "ok P2-2 calls beside parts that are not dots only" 0
tf $'f := func() string { return "" }\n\tb, _ := os.ReadFile(filepath.Join(dir, "v" + f() + ".json")); t.Log(len(b))'; expect "ok P2-2 a one-letter part that does not lead" 0
tf $'f := func() string { return "" }\n\tb, _ := os.ReadFile("_" + f() + ".txt"); t.Log(len(b))'; expect "ok P2-2 a one-character lead that is not a letter" 0
# P2-2: still refused where folding matters: after a leading part that may be "" or one letter (a root or a drive)
tf $'f := func() string { return "" }\n\tb, _ := os.ReadFile("" + f() + "x"); t.Log(len(b))'; expect "P2-2 a call after an empty leading literal" 3 "could become a root or a drive"
tf $'f := func() string { return ":" }\n\tb, _ := os.ReadFile("C" + f() + "/x"); t.Log(len(b))'; expect "P2-2 a call after a one-letter leading literal" 3 "could become a root or a drive"
tf $'f := func() string { return ":" }\n\tb, _ := os.ReadFile(strings.TrimSpace("x") + "C" + f() + "/x"); t.Log(len(b))'; expect "P2-2 a call after a leading run that may end as one letter" 3 "could become a root or a drive"
tf $'f := func() string { return ":" }\n\tb, _ := os.ReadFile(filepath.Join("C" + f(), "x")); t.Log(len(b))'; expect "ok P2-2 a call after the last literal of a run (a known limit)" 0
# P2-2: and beside a path part made of dots only (a ..)
tf $'f := func() string { return "" }\n\tb, _ := os.ReadFile("." + f() + "./x"); t.Log(len(b))'; expect "P2-2 a call between dots" 3 "could become .."
tf $'f := func() string { return "" }\n\t_, _ = os.ReadDir(filepath.Join(dir, "x/." + f() + "./y"))'; expect "P2-2 a call after a dots-only last part" 3 "could become .."
tf $'f := func() string { return "." }\n\t_, _ = os.ReadDir(filepath.Join(dir, "x/" + f() + "./y"))'; expect "P2-2 a call before a dots-only first part" 3 "could become .."
tf $'f := func() string { return "" }\n\t_, _ = os.ReadDir(filepath.Join(dir, "x/." + "" + f() + "y"))'; expect "P2-2 a dots-only part ended by an empty literal" 3 "could become .."
tf $'f := func() string { return "" }\n\t_, _ = os.ReadDir(filepath.Join(dir, `x\\.` + f() + ".y"))'; expect "P2-2 a dots-only part after a backslash" 3 "could become .."
tf $'f := func() string { return "." }\n\t_, _ = os.ReadDir(filepath.Join(dir, "x/" + f() + "."))'; expect "P2-2 a call before a dots-only last value" 3 "could become .."
tf $'f := func() string { return "." }\n\t_, _ = os.ReadDir(filepath.Join(dir, "x/" + f() + strings.TrimSpace("") + "./y"))'; expect "P2-2 a dots-only first part after an empty conversion" 3 "could become .."
tf $'f := func() string { return "." }\n\t_, _ = os.ReadDir(filepath.Join(dir, "x/" + f() + ". /y"))'; expect "gate P3 a call before a dot-and-space first part" 3 "could become .."
tf $'f := func() string { return "a" }\n\tb, _ := os.ReadFile(filepath.Join(dir, "x/" + f() + ". b/y")); t.Log(len(b))'; expect "ok gate P3 a dot, a space and a name is no dots-only part" 0
# outside a path, a call between literals is not folded: the decided known limit (owner 12-09 GATE-SPELL-Q), pinned
tf $'f := func() string { return "" }\n\tm := reflect.ValueOf(t).MethodByName("Unsafe" + f() + "Pointer"); _ = m'; expect "ok a call between the parts of a ruled method name (the known limit)" 0
tf $'f := func() string { return "" }\n\t_ = flag.Set("test." + f() + "cpuprofile", dir)'; expect "ok a call between the parts of a testing flag (the known limit)" 0
tf $'f := func() string { return "" }\n\tt.Log("Unsafe" + f() + "Ptr", "test." + f() + "v", "Set" + f() + "env2")'; expect "ok P2-2 a call between literals that join into no ruled name" 0
tf $'u := ""\n\tm := reflect.ValueOf(t).MethodByName("Unsafe" + u + "Pointer"); _ = m'; expect "ok P2-2 a name between the parts of a ruled name (the variable limit)" 0
# P3-3: the gate refuses a file whose brackets do not balance outside strings, runes and comments
tf $'x := (1 + 2))\n\t_ = x'; expect "P3-3 a closer with no opener" 3 "cannot read this file"
tf $'x := []int{1, 2\n\t_ = x'; expect "P3-3 a bracket left open" 3 "cannot read this file"
tf $'x := (1 + 2]\n\t_ = x'; expect "P3-3 a closer that does not match" 3 "cannot read this file"
tf $'s := "a(b"\n\tt.Log(strings.IndexByte(s, \')\'), \'(\', "[", `{`) // ) ] }\n\t/* ( [ { */'; expect "ok P3-3 brackets inside strings, runes and comments" 0

echo "test-gate-bypass: $pass passed, $fail failed ($GATE)"
[ $fail -eq 0 ]
