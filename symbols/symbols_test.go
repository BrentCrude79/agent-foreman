package symbols

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestAllowlist(t *testing.T) {
	// The allowlist is configuration: name roots of no particular project and
	// check what the patterns accept, refuse through a deny substring, and a
	// path that is outside every root.
	SetRoots([]string{"internal/**", "cmd/**", "pkg/**/*.go", "app/src/**", "client/src/**/*.kt", "docs/notes/*.md", "docs/design/*.md"})
	SetDeny([]string{"_private", ".key", ".env", ".properties", "node_modules", "vendor", "tmp/"})
	defer SetRoots(nil)
	defer SetDeny(nil)
	// in order: a deny substring wins over every pattern; a pattern that takes
	// one extension refuses the others ("pkg/**/*.go" refuses pkg/c/x.c,
	// "*.kt" refuses Foo.java); a file one level too deep, one outside every
	// root and one outside the tree are refused.
	refused := []string{
		"internal/alpha/keys_private.go",
		"internal/config/relative.env",
		"cmd/x/.env.local",
		"pkg/c/x.c",
		"app/node_modules/x.js",
		"app/src/node_modules/x.js",
		"internal/vendor/x.go",
		"client/notes.properties",
		"client/src/main/x.properties",
		"internal/tmp/x.go",
		"internal/server.key",
		"client/src/main/Foo.java",
		"docs/notes/sub/x.md",
		"docs/handoff/x.md",
		"docs/ops/x.md",
		"docs/notes/x.txt",
		"README.md",
		"../internal/x.go",
		"/internal/x.go",
		"",
	}
	for _, p := range refused {
		if Allowed(p) {
			t.Errorf("Allowed(%q) = true, want refused", p)
		}
	}
	ok := []string{
		"internal/alpha/check.go", "cmd/tool/main.go", "pkg/go/x.go", "app/src/api/example.ts",
		"client/src/main/java/com/example/A.kt", "docs/notes/a-plan.md", "docs/design/notes.md",
	}
	for _, p := range ok {
		if !Allowed(p) {
			t.Errorf("Allowed(%q) = false, want allowed", p)
		}
	}
	if Indexable("internal/x/data.json") || !Indexable("internal/x/a.go") || !IsDoc("docs/notes/a.md") {
		t.Error("Indexable/IsDoc wrong")
	}
}

func TestTokenise(t *testing.T) {
	cases := map[string][]string{
		"HTTPServer starts":              {"http", "server", "start"},
		"key_check":                      {"key", "check"},
		"Where does the key check fail?": {"key", "check", "fail"},
		"parseJSONBody2":                 {"parse", "json", "body2"},
		"a b the of":                     nil,
		"sessions status class":          {"session", "statu", "class"},
		"FinishCleanup writes a mark":    {"finish", "cleanup", "write", "mark"},
	}
	for in, want := range cases {
		got := Tokenise(in)
		if !reflect.DeepEqual(got, want) && !(len(got) == 0 && len(want) == 0) {
			t.Errorf("Tokenise(%q) = %v, want %v", in, got, want)
		}
	}
	if got := Terms("check check Check key"); !reflect.DeepEqual(got, []string{"check", "key"}) {
		t.Errorf("Terms dedupe = %v", got)
	}
}

func TestParseGo(t *testing.T) {
	src := `package p

import (
	"fmt"
	str "strings"
	"example.com/x/v2"
)

// Check checks the token code.
type Check struct{}

const Limit = 3

var a, b = 1, 2

// Allow reports whether a call may pass.
func (g *Check) Allow() bool { helper(); fmt.Println("x"); str.ToLower("x"); g.other(); x.Do(); return true }

func helper() {}
`
	syms, calls, err := ParseGo("internal/p/p.go", []byte(src))
	if err != nil {
		t.Fatal(err)
	}
	have := map[string]Symbol{}
	for _, s := range syms {
		have[s.Name] = s
	}
	for _, n := range []string{"Check", "Limit", "a", "b", "Check.Allow", "helper"} {
		if _, ok := have[n]; !ok {
			t.Errorf("symbol %s missing: %v", n, syms)
		}
	}
	if have["Check.Allow"].Line != 17 || have["Check.Allow"].Kind != "method" || !strings.Contains(have["Check.Allow"].Doc, "whether a call") {
		t.Errorf("Check.Allow = %+v", have["Check.Allow"])
	}
	if !strings.Contains(have["Check"].Doc, "token code") {
		t.Errorf("type doc = %q", have["Check"].Doc)
	}
	var names []string
	for _, c := range calls {
		names = append(names, c.Name)
	}
	want := []string{"helper", "fmt.Println", "str.ToLower", "other", "x.Do"}
	if !reflect.DeepEqual(names, want) {
		t.Errorf("calls = %v, want %v", names, want)
	}
	// a file that does not parse still yields what the parser recovered or nothing, without panic
	if _, _, err := ParseGo("x.go", []byte("package p\nfunc (")); err == nil {
		t.Error("broken file should report an error")
	}
}

func TestParseKotlinAndMarkdown(t *testing.T) {
	kt := "package a\n\n/** Reads the config. */\nclass ConfigLoader {\n  override fun getName(): String = \"x\"\n  private suspend fun String.loadIt() {}\n}\nobject Util\n"
	syms := ParseKotlin("a.kt", []byte(kt))
	var got []string
	for _, s := range syms {
		got = append(got, s.Kind+":"+s.Name)
	}
	if !reflect.DeepEqual(got, []string{"class:ConfigLoader", "fun:getName", "fun:loadIt", "object:Util"}) {
		t.Errorf("kotlin = %v", got)
	}
	if !strings.Contains(syms[0].Doc, "Reads the config") {
		t.Errorf("kotlin doc = %q", syms[0].Doc)
	}
	md := "# Title\ntext\n```\n# not a heading\n```\n## Second ##\n"
	hs := ParseMarkdown("a.md", []byte(md))
	if len(hs) != 2 || hs[0].Name != "Title" || hs[1].Name != "Second" || hs[1].Line != 6 {
		t.Errorf("markdown = %+v", hs)
	}
}

// ---- a temporary git repo ----

func gitRun(t *testing.T, dir string, args ...string) string {
	t.Helper()
	c := exec.Command("git", append([]string{"-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"}, args...)...)
	out, err := c.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return string(out)
}

func writeFile(t *testing.T, root, rel, content string) {
	t.Helper()
	p := filepath.Join(root, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func makeRepo(t *testing.T) string {
	t.Helper()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("no git")
	}
	dir := t.TempDir()
	gitRun(t, dir, "init", "-q", "-b", "master")
	writeFile(t, dir, "internal/alpha/check.go", "package alpha\n\n// tokenCheckAllows decides whether the token check lets a session through.\nfunc tokenCheckAllows() bool { return cooldown() }\n\nfunc cooldown() bool { return false }\n")
	writeFile(t, dir, "internal/alpha/check_test.go", "package alpha\n\nfunc TestCheck(t *testing.T) { tokenCheckAllows() }\n")
	writeFile(t, dir, "internal/beta/cleanup.go", "package beta\n\nimport \"x/alpha\"\n\nfunc FinishCleanup() { alpha.Reset() }\n")
	writeFile(t, dir, "internal/alpha/keys_private.go", "package alpha\n\nfunc SecretKeyLoader() {}\n")
	writeFile(t, dir, "internal/config/relative.env", "TOKEN=abcdef\ntokencheck=1\n")
	writeFile(t, dir, "pkg/c/x.c", "int tokencheck(void){return 0;}\n")
	writeFile(t, dir, "app/node_modules/x.js", "function tokenCheck(){}\n")
	writeFile(t, dir, "app/src/api/door.ts", "/** Rings the door. */\nexport function ringDoor(): void { keyCheck(); }\nexport const limit = 3;\nclass Door { open() { ringDoor(); } }\n")
	writeFile(t, dir, "docs/notes/a-plan.md", "# Team notes\n## Sweep worker\ntext\n")
	writeFile(t, dir, "client/src/main/K.kt", "class ConfigLoader {\n  fun readConfig() {}\n}\n")
	gitRun(t, dir, "add", "-A")
	gitRun(t, dir, "commit", "-q", "-m", "init")
	return dir
}

// tsModule is the typescript.js the TypeScript parser loads, from the
// FOREMAN_TS_MODULE environment variable: unset (the default), a path that
// is not there, or no node leaves TypeScript out and the tests that need it
// skip cleanly.
func tsModule() string {
	m := os.Getenv("FOREMAN_TS_MODULE")
	if m == "" {
		return ""
	}
	if _, err := os.Stat(m); err != nil {
		return ""
	}
	if _, err := exec.LookPath("node"); err != nil {
		return ""
	}
	return m
}

func buildIdx(t *testing.T, repo string) (string, *Index, string) {
	t.Helper()
	out := t.TempDir()
	p, idx, err := Build(context.Background(), BuildOptions{Repo: repo, Rev: "master", OutDir: out, TSModule: tsModule(), Now: func() time.Time { return time.Date(2026, 11, 23, 12, 0, 0, 0, time.UTC) }})
	if err != nil {
		t.Fatal(err)
	}
	return p, idx, out
}

func TestBuildUsesCommittedTreeAndAllowlistOnly(t *testing.T) {
	repo := makeRepo(t)
	// a local edit that was never committed must not leak into the index
	writeFile(t, repo, "internal/alpha/check.go", "package alpha\n\nfunc UncommittedOnly() {}\n")
	writeFile(t, repo, "internal/alpha/untracked.go", "package alpha\n\nfunc UntrackedOnly() {}\n")
	p, idx, _ := buildIdx(t, repo)
	if !strings.HasPrefix(filepath.Base(p), "symbols-"+idx.Commit[:12]) {
		t.Errorf("file name %s", p)
	}
	have := map[string]bool{}
	for _, s := range idx.Symbols {
		have[s.Name] = true
		if !Allowed(s.File) {
			t.Errorf("symbol from a refused path: %+v", s)
		}
	}
	for _, n := range []string{"tokenCheckAllows", "cooldown", "FinishCleanup", "ConfigLoader", "readConfig", "Sweep worker"} {
		if !have[n] {
			t.Errorf("symbol %q missing", n)
		}
	}
	for _, n := range []string{"UncommittedOnly", "UntrackedOnly", "SecretKeyLoader"} {
		if have[n] {
			t.Errorf("symbol %q must not be indexed", n)
		}
	}
	for f := range idx.Files {
		if strings.Contains(f, "_private") || strings.HasSuffix(f, ".env") || strings.HasPrefix(f, "pkg/c/") || strings.Contains(f, "node_modules") {
			t.Errorf("file %s in the index", f)
		}
	}
	if idx.Built.IsZero() || idx.Files["internal/alpha/check.go"] == "" {
		t.Errorf("missing build time or blob hash: %v", idx.Built)
	}
	if idx.Callers["cooldown"].N != 1 || idx.Callers["alpha.Reset"].N != 1 {
		t.Errorf("callers: cooldown=%v alpha.Reset=%v", idx.Callers["cooldown"], idx.Callers["alpha.Reset"])
	}
	if tsModule() != "" {
		if !have["ringDoor"] || !have["limit"] || !have["Door.open"] {
			t.Errorf("TypeScript symbols missing: %v", have)
		}
		if idx.Callers["ringDoor"].N != 1 {
			t.Errorf("ts callers: %v", idx.Callers["ringDoor"])
		}
	}
	if _, _, err := Build(context.Background(), BuildOptions{Repo: repo, Rev: "--output=x", OutDir: t.TempDir()}); err == nil {
		t.Error("an option-looking revision must be refused")
	}
}

func TestBuildWithoutTypeScriptNotes(t *testing.T) {
	repo := makeRepo(t)
	_, idx, err := Build(context.Background(), BuildOptions{Repo: repo, Rev: "master", OutDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	if len(idx.Notes) == 0 || !strings.Contains(idx.Notes[0], "TypeScript skipped") {
		t.Errorf("notes = %v", idx.Notes)
	}
}

func TestWriteAtomic(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "symbols-x.json")
	if err := WriteAtomic(target, []byte("old")); err != nil {
		t.Fatal(err)
	}
	if err := WriteAtomic(target, []byte("new")); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(target); string(b) != "new" {
		t.Errorf("content %q", b)
	}
	// a failing swap (the target is a non-empty folder) leaves the old state and no temp file
	bad := filepath.Join(dir, "bad")
	os.MkdirAll(filepath.Join(bad, "inner"), 0o755)
	if err := WriteAtomic(bad, []byte("x")); err == nil {
		t.Error("renaming over a folder should fail")
	}
	ents, _ := os.ReadDir(dir)
	for _, e := range ents {
		if strings.Contains(e.Name(), ".tmp-") {
			t.Errorf("temp file left behind: %s", e.Name())
		}
	}
	if _, err := os.Stat(filepath.Join(bad, "inner")); err != nil {
		t.Error("existing folder damaged")
	}
}

func TestLoadNewestPicksNewestAndChecksVersion(t *testing.T) {
	dir := t.TempDir()
	if _, _, err := LoadNewest(dir); err == nil {
		t.Error("empty folder should fail")
	}
	old := filepath.Join(dir, "symbols-aaaaaaaaaaaa.json")
	nw := filepath.Join(dir, "symbols-bbbbbbbbbbbb.json")
	os.WriteFile(old, []byte(`{"version":1,"commit":"aaaaaaaaaaaaaaaa"}`), 0o644)
	os.WriteFile(nw, []byte(`{"version":1,"commit":"bbbbbbbbbbbbbbbb"}`), 0o644)
	os.Chtimes(old, time.Now().Add(-time.Hour), time.Now().Add(-time.Hour))
	idx, _, err := LoadNewest(dir)
	if err != nil || idx.Rev12() != "bbbbbbbbbbbb" {
		t.Fatalf("got %v %v", idx, err)
	}
	os.WriteFile(nw, []byte(`{"version":99}`), 0o644)
	if _, _, err := LoadNewest(dir); err == nil {
		t.Error("a wrong version should fail")
	}
}

func searchOpts(repo, idxDir string) Options {
	return Options{Repo: Repo{Dir: repo}, Rev: "master", IndexDir: idxDir, K: 8, Scope: "code"}
}

func TestSearchRanksSymbolsAndFlagsChanged(t *testing.T) {
	repo := makeRepo(t)
	_, _, idxDir := buildIdx(t, repo)
	o := searchOpts(repo, idxDir)
	out := Search(context.Background(), o, "where does the token check decide a session")
	if len(out.Results) == 0 || out.Results[0].File != "internal/alpha/check.go" || out.Results[0].Source != "symbol" {
		t.Fatalf("results = %+v notes=%v", out.Results, out.Notes)
	}
	if out.Results[0].Changed {
		t.Error("unchanged file flagged as changed")
	}
	line := out.Results[0].Format()
	if !strings.Contains(line, "[symbol]") || !strings.Contains(line, "indexed@") || !strings.Contains(line, "changed-since-indexed=no") {
		t.Errorf("format = %q", line)
	}
	for _, r := range out.Results {
		if strings.Contains(r.File, "_private") || strings.HasSuffix(r.File, ".env") || strings.HasPrefix(r.File, "pkg/c/") {
			t.Errorf("refused path in results: %s", r.File)
		}
	}
	// a new commit that changes the file flips the flag; an unrelated file stays no
	writeFile(t, repo, "internal/alpha/check.go", "package alpha\n\n// tokenCheckAllows decides whether the token check lets a session through.\nfunc tokenCheckAllows() bool { return true }\n")
	gitRun(t, repo, "commit", "-q", "-am", "edit")
	out = Search(context.Background(), o, "token check")
	var check, clean *Result
	for i := range out.Results {
		if out.Results[i].File == "internal/alpha/check.go" {
			check = &out.Results[i]
		}
	}
	if check == nil || !check.Changed || !strings.Contains(check.Format(), "changed-since-indexed=yes") {
		t.Errorf("changed flag not set: %+v", check)
	}
	out = Search(context.Background(), o, "finish cleanup")
	for i := range out.Results {
		if out.Results[i].File == "internal/beta/cleanup.go" {
			clean = &out.Results[i]
		}
	}
	if clean == nil || clean.Changed {
		t.Errorf("unchanged file flagged: %+v", clean)
	}
	// docs scope only returns markdown
	o.Scope = "docs"
	out = Search(context.Background(), o, "sweep worker")
	if len(out.Results) == 0 || !IsDoc(out.Results[0].File) {
		t.Errorf("docs scope: %+v", out.Results)
	}
}

func TestSearchGrepFallbackLabelWithoutIndex(t *testing.T) {
	repo := makeRepo(t)
	o := searchOpts(repo, t.TempDir()) // no index there
	out := Search(context.Background(), o, "tokenCheckAllows cooldown")
	if len(out.Results) == 0 {
		t.Fatalf("no results, notes %v", out.Notes)
	}
	if len(out.Notes) == 0 || !strings.Contains(out.Notes[0], "plain grep only") {
		t.Errorf("notes = %v", out.Notes)
	}
	for _, r := range out.Results {
		if r.Source != "unranked grep" || !strings.Contains(r.Format(), "[unranked grep]") || !strings.Contains(r.Format(), "indexed@none") {
			t.Errorf("result not labelled: %q", r.Format())
		}
	}
}

func TestSearchSymbolStageTimeoutFallsBackToGrep(t *testing.T) {
	repo := makeRepo(t)
	_, idx, _ := buildIdx(t, repo)
	o := searchOpts(repo, "")
	o.Index = idx
	o.SymbolBudget = time.Second
	t0 := time.Now()
	n := 0
	clock = func() time.Time { n++; return t0.Add(time.Duration(n) * time.Minute) } // every reading is a minute later
	defer func() { clock = time.Now }()
	out := Search(context.Background(), o, "tokenCheckAllows")
	if len(out.Results) == 0 {
		t.Fatalf("no results: %v", out.Notes)
	}
	if !strings.Contains(strings.Join(out.Notes, "\n"), "symbol stage too slow") {
		t.Errorf("notes = %v", out.Notes)
	}
	for _, r := range out.Results {
		if r.Source != "unranked grep" {
			t.Errorf("fallback result labelled %q", r.Source)
		}
	}
}

func TestSearchNoTermsAndBadScope(t *testing.T) {
	out := Search(context.Background(), Options{}, "where is the")
	if len(out.Results) != 0 || len(out.Notes) == 0 {
		t.Errorf("out = %+v", out)
	}
}

func TestNotesSearchPlainTextAndRefusals(t *testing.T) {
	root := t.TempDir()
	writeFile(t, root, "questions.md", "- the sweep Worker question, mail me at someone@example.com or 198.51.100.20\n")
	writeFile(t, root, "briefs/a.md", "nothing here\n")
	writeFile(t, root, "briefs/notes_private.md", "cleanup secret\n")
	writeFile(t, root, "reviews/r1/notes.md", "sweep worker finding about the worker\n")
	res := SearchNotes(root, Terms("sweep worker"), 5)
	if len(res) != 2 {
		t.Fatalf("results = %+v", res)
	}
	for _, r := range res {
		if r.Source != "note" || strings.Contains(r.File, "_private") {
			t.Errorf("bad note result %+v", r)
		}
		f := r.Format()
		if strings.Contains(f, "someone@example.com") || strings.Contains(f, "198.51.100.20") {
			t.Errorf("unscrubbed note: %q", f)
		}
		if !strings.HasSuffix(f, "[note]") {
			t.Errorf("format %q", f)
		}
	}
	// which notes may be read is configuration: naming only the top level
	// leaves the nested file out.
	SetNotesGlobs([]string{"*.md"})
	if res := SearchNotes(root, Terms("sweep worker"), 5); len(res) != 1 {
		t.Errorf("one pattern only: %+v", res)
	}
	SetNotesGlobs(nil) // back to DefaultNotesGlobs for the rest of this test
	// all scope reserves room for notes
	repo := makeRepo(t)
	_, _, idxDir := buildIdx(t, repo)
	o := searchOpts(repo, idxDir)
	o.Scope, o.NotesRoot, o.K = "all", root, 3
	out := Search(context.Background(), o, "sweep worker")
	notes := 0
	for _, r := range out.Results {
		if r.Source == "note" {
			notes++
		}
	}
	if notes != 2 || len(out.Results) > 3 {
		t.Errorf("all scope: %+v", out.Results)
	}
	o.Scope = "notes"
	if out := Search(context.Background(), o, "sweep worker"); len(out.Results) != 2 {
		t.Errorf("notes scope: %+v", out.Results)
	}
}

func TestScrub(t *testing.T) {
	in := "mail a.b@c.example from 192.0.2.1 token abcdefghijklmnopqrstuvwxyz0123456789ABCD end"
	got := Scrub(in)
	if strings.Contains(got, "a.b@c.example") || strings.Contains(got, "192.0.2.1") || strings.Contains(got, "abcdefghijkl") {
		t.Errorf("scrub = %q", got)
	}
}

func TestInterleaveOrderIndependentOfK(t *testing.T) {
	mk := func(p string, n int) []Result {
		var r []Result
		for i := 0; i < n; i++ {
			r = append(r, Result{File: p + string(rune('a'+i))})
		}
		return r
	}
	got := interleave(mk("s", 8), mk("g", 3))
	var names []string
	for _, r := range got {
		names = append(names, r.File)
	}
	want := "sa sb sc sd se ga sf gb sg gc sh"
	if strings.Join(names, " ") != want {
		t.Errorf("order = %v", names)
	}
}

// questionsFixture is the fixed question file shape: "Qn. text" with an
// "expected: path" under each one.
const questionsFixture = "# set\n\nQ1. Where does the token check decide a session?\nexpected: internal/alpha/check.go\n\nQ2. Where is cleanup finished?\nexpected: internal/beta/cleanup.go\n\nQ3. Where is the thing that does not exist anywhere?\nexpected: internal/nothing.go\n"

func TestEvalOnTempRepo(t *testing.T) {
	repo := makeRepo(t)
	_, _, idxDir := buildIdx(t, repo)
	qf := filepath.Join(t.TempDir(), "q.md")
	os.WriteFile(qf, []byte(questionsFixture), 0o644)
	var sb strings.Builder
	tot, err := Eval(context.Background(), searchOpts(repo, idxDir), qf, &sb)
	if err != nil {
		t.Fatal(err)
	}
	if tot.Questions != 3 || tot.ForemanTop8 != 2 || tot.GrepTop8 < 1 {
		t.Errorf("totals %+v\n%s", tot, sb.String())
	}
	if !strings.Contains(sb.String(), "miss") || !strings.Contains(sb.String(), "top 8:") {
		t.Errorf("table:\n%s", sb.String())
	}
	if _, err := ParseQuestions("Q1. text\n"); err == nil {
		t.Error("a question without an expected file must fail")
	}
	if _, err := ParseQuestions("nothing"); err == nil {
		t.Error("no questions must fail")
	}
}

func TestQuestionFileParsesAndExpectedPathsAreIndexable(t *testing.T) {
	// The question set is a file the operator writes, so it is built here: the
	// numbering must survive the parse and every expected path must be one
	// this tool would index.
	qf := filepath.Join(t.TempDir(), "q.md")
	if err := os.WriteFile(qf, []byte(questionsFixture), 0o644); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(qf)
	if err != nil {
		t.Fatal(err)
	}
	qs, err := ParseQuestions(string(b))
	if err != nil || len(qs) != 3 {
		t.Fatalf("%d questions, %v", len(qs), err)
	}
	for i, q := range qs {
		if q.N != i+1 || q.Text == "" || q.Expected == "" {
			t.Errorf("question %+v", q)
		}
		if !Indexable(q.Expected) {
			t.Errorf("Q%d expects a non-indexable file %s", q.N, q.Expected)
		}
	}
}
