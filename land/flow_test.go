package land

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"foreman/config"
	"foreman/slots"
)

// ---- fake runner: the test binary itself, selected through config ----

type rule struct {
	Match string // regexp over "<label> <go args>" (remote) or "node <args>" (local node)
	Out   string
	Exit  int
	// JSON is written to the path of a --outputFile= argument (a jest report),
	// with {CWD} replaced by the command's working folder (forward slashes).
	JSON string
}

func TestHelperProcess(t *testing.T) {
	if os.Getenv("GO_WANT_HELPER") != "1" {
		return
	}
	args := os.Args
	for i, a := range args {
		if a == "--" {
			args = args[i+1:]
			break
		}
	}
	var key string
	if len(args) >= 5 && args[2] == "--rev" { // src label --rev sha -- go args
		key = args[1] + " " + strings.Join(args[5:], " ")
	} else {
		key = "node " + strings.Join(args, " ")
	}
	data, err := os.ReadFile(os.Getenv("FOREMAN_FAKE"))
	if err != nil {
		fmt.Fprintln(os.Stderr, "fake: no scenario:", err)
		os.Exit(99)
	}
	var rules []rule
	if err := json.Unmarshal(data, &rules); err != nil {
		fmt.Fprintln(os.Stderr, "fake: bad scenario:", err)
		os.Exit(99)
	}
	for _, r := range rules {
		if regexp.MustCompile(r.Match).MatchString(key) {
			if r.JSON != "" {
				cwd, _ := os.Getwd()
				for _, a := range args {
					if p, ok := strings.CutPrefix(a, "--outputFile="); ok {
						_ = os.WriteFile(p, []byte(strings.ReplaceAll(r.JSON, "{CWD}", filepath.ToSlash(cwd))), 0o644)
					}
				}
			}
			fmt.Print(r.Out)
			os.Exit(r.Exit)
		}
	}
	fmt.Fprintln(os.Stderr, "fake: no rule for", key)
	os.Exit(98)
}

func git(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(), "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@t", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@t")
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

func write(t *testing.T, path, s string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(s), 0o644); err != nil {
		t.Fatal(err)
	}
}

type env struct {
	t       *testing.T
	repo    string
	cfg     *config.Config
	out     bytes.Buffer
	land    *Land
	fake    string
	baseSHA string
}

const trailerOK = "buildbox-gotest: exit=0 seconds=3\n"

// newEnv makes the throwaway repo and config every land flow test runs on.
func newEnv(t *testing.T, tags ...config.Tag) *env {
	t.Helper()
	root := t.TempDir()
	e := &env{t: t, repo: filepath.Join(root, "repo")}
	if err := os.MkdirAll(e.repo, 0o755); err != nil {
		t.Fatal(err)
	}
	git(t, e.repo, "init", "-q", "-b", "master")
	write(t, filepath.Join(e.repo, "go.mod"), "module t\n\ngo 1.20\n")
	write(t, filepath.Join(e.repo, "a.go"), "package t\n\nvar A = 1\n")
	write(t, filepath.Join(e.repo, "cf", "package.json"), "{}\n")
	git(t, e.repo, "add", "-A")
	git(t, e.repo, "commit", "-q", "-m", "base")
	e.baseSHA = git(t, e.repo, "rev-parse", "HEAD")

	if len(tags) == 0 {
		tags = []config.Tag{{Name: "default"}}
	}
	bin := filepath.ToSlash(os.Args[0])
	runner := []string{bin, "-test.run=^TestHelperProcess$", "--"}
	e.cfg = &config.Config{
		Repo: filepath.ToSlash(e.repo), Worktrees: filepath.ToSlash(filepath.Join(root, "wt")), Out: filepath.ToSlash(filepath.Join(root, "out")),
		Master: "master", BuildHost: "buildbox", BuildTargets: []string{"./..."}, ExcludePattern: "/tmp$|/tmp/", Tags: tags,
		Hosts: map[string]config.Host{
			"buildbox": {Runner: runner, Slots: map[string]int{"heavy": 2}},
			"laptop":   {Runner: runner, Slots: map[string]int{"heavy": 1}},
			"desktop":  {Local: true, Slots: map[string]int{"gotest": 3, "node": 2}},
		},
		Suites: map[string]config.Suite{
			"alpha":  {Kind: "go", Packages: []string{"./r/..."}, GoFlags: []string{"-count=1"}, Timeout: "5m", Hosts: []string{"buildbox"}},
			"other":  {Kind: "go", Packages: []string{"./o/..."}, GoFlags: []string{"-count=1"}, Timeout: "5m", Hosts: []string{"laptop"}},
			"worker": {Kind: "node", Host: "desktop", Dir: "cf", ChangedPrefix: "cf", Steps: []config.Step{{Name: "test", Cmd: []string{bin, "-test.run=^TestHelperProcess$", "--", "npmtest"}}}},
		},
		SuiteOrder: []string{"alpha", "other", "worker"},
		MaxReruns:  10, RerunCount: 5,
	}
	if err := e.cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	e.fake = filepath.Join(root, "fake.json")
	for k, v := range map[string]string{"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"} {
		t.Setenv(k, v)
	}
	t.Setenv("GO_WANT_HELPER", "1")
	t.Setenv("FOREMAN_FAKE", e.fake)
	e.land = New(e.cfg, slots.NewInProcess(e.cfg.SlotLimits()), &e.out)
	return e
}

func (e *env) scenario(rules ...rule) {
	e.t.Helper()
	data, _ := json.Marshal(rules)
	write(e.t, e.fake, string(data))
}

// branch makes a commit on a new branch off the base and returns its name.
func (e *env) branch(name string, files map[string]string) string {
	e.t.Helper()
	git(e.t, e.repo, "checkout", "-q", "-b", name, e.baseSHA)
	for p, s := range files {
		write(e.t, filepath.Join(e.repo, p), s)
	}
	git(e.t, e.repo, "add", "-A")
	git(e.t, e.repo, "commit", "-q", "-m", "work on "+name)
	git(e.t, e.repo, "checkout", "-q", "master")
	return name
}

func (e *env) run(label string, only []string, refs ...string) int {
	e.t.Helper()
	e.out.Reset()
	return e.land.Run(context.Background(), RunOptions{Label: label, Only: only, Refs: refs})
}

func (e *env) verdict(label string) string {
	e.t.Helper()
	b, err := os.ReadFile(filepath.Join(e.cfg.Out, "land", label, "verdict.md"))
	if err != nil {
		e.t.Fatal(err)
	}
	return string(b)
}

func (e *env) noWorktree(label string) {
	e.t.Helper()
	if _, err := os.Stat(filepath.Join(e.cfg.Worktrees, "land-"+label)); err == nil {
		e.t.Fatalf("worktree land-%s was not removed", label)
	}
	if out := git(e.t, e.repo, "worktree", "list"); strings.Count(out, "\n") != 0 {
		e.t.Fatalf("worktree list should hold only the main checkout:\n%s", out)
	}
}

func okStream(pkg string, tests ...string) string {
	var b strings.Builder
	for _, tn := range tests {
		b.WriteString(passEv(pkg, tn))
	}
	b.WriteString(`{"Action":"pass","Package":"` + pkg + `"}` + "\n" + trailerOK)
	return b.String()
}

func failStream(pkg, test string) string {
	return failEv(pkg, test) + `{"Action":"fail","Package":"` + pkg + `"}` + "\n" + "buildbox-gotest: exit=1 seconds=4\n"
}

func rerun5fail(test string) string {
	return strings.ReplaceAll(rerun(5, 2, test), `"Package":"p"`, `"Package":"t/r"`)
}

func rerun5pass(test string) string {
	return strings.ReplaceAll(rerun(5, 0, test), `"Package":"p"`, `"Package":"t/r"`)
}

var buildOK = rule{Match: `^ln-\w+-(build|vet)-`, Out: trailerOK}

func TestCleanLanding(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(buildOK, rule{Match: `^ln-c-alpha-default `, Out: okStream("t/r", "TestA")}, rule{Match: `^ln-c-other-default `, Out: okStream("t/o", "TestB")})
	if code := e.run("c", []string{"alpha", "other"}, br); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	v := e.verdict("c")
	if !strings.Contains(v, "CLEAN") || strings.Count(v, "\n") > MaxVerdictLines {
		t.Fatalf("verdict:\n%s", v)
	}
	if !strings.Contains(v, "alpha/default on buildbox: ok") || !strings.Contains(v, "other/default on laptop: ok") {
		t.Fatalf("suites missing:\n%s", v)
	}
	e.noWorktree("c")
	if _, err := os.Stat(filepath.Join(e.cfg.Out, "land", "c", "raw")); err != nil {
		t.Fatal("raw logs missing")
	}
}

func TestNewFailureConfirmedByRerun(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(buildOK,
		rule{Match: `^ln-n-rr0 .*-run \^TestBad\$`, Out: rerun5fail("TestBad"), Exit: 1},
		rule{Match: `^ln-n-alpha-default `, Out: failStream("t/r", "TestBad"), Exit: 1})
	code := e.run("n", []string{"alpha"}, br)
	if code != ExitNew {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	v := e.verdict("n")
	if !strings.Contains(v, "NEW (1)") || !strings.Contains(v, "TestBad") || !strings.Contains(v, "still bad") {
		t.Fatalf("verdict:\n%s", v)
	}
}

func TestFlakyIsNotNew(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(buildOK,
		rule{Match: `^ln-f-rr0 `, Out: rerun5pass("TestBad")},
		rule{Match: `^ln-f-alpha-default `, Out: failStream("t/r", "TestBad"), Exit: 1})
	code := e.run("f", []string{"alpha"}, br)
	if code != ExitClean {
		t.Fatalf("a flaky test must not fail the landing: exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("f"); !strings.Contains(v, "flaky (1)") || strings.Contains(v, "NEW (") {
		t.Fatalf("verdict:\n%s", v)
	}
}

func TestRerunArgsAreSameHostAndTag(t *testing.T) {
	e := newEnv(t, config.Tag{Name: "default"}, config.Tag{Name: "dev", Tags: "lab_only"})
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	// only the dev tag run fails; its rerun must carry -tags and -count=5
	e.scenario(buildOK,
		rule{Match: `^ln-ra-rr0 .*-count=5 .*-run \^TestBad\$.*-tags lab_only t/r$`, Out: rerun5pass("TestBad")},
		rule{Match: `^ln-ra-alpha-dev `, Out: failStream("t/r", "TestBad"), Exit: 1},
		rule{Match: `^ln-ra-alpha-default `, Out: okStream("t/r", "TestA")})
	if code := e.run("ra", []string{"alpha"}, br); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
}

func TestKnownFailureNeedsNoRerun(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(buildOK, rule{Match: `^ln-base-`, Out: failStream("t/r", "TestBad"), Exit: 1}, rule{Match: `^ln-base-.*other`, Out: okStream("t/o", "TestB")})
	e.out.Reset()
	if code := e.land.Baseline(context.Background(), "master"); code != ExitClean {
		t.Fatalf("baseline exit %d\n%s", code, e.out.String())
	}
	if _, err := os.Stat(filepath.Join(e.cfg.Out, "baselines", ShortRev(e.baseSHA)+".json")); err != nil {
		t.Fatalf("baseline file: %v", err)
	}
	// no rerun rule: a rerun would hit "no rule" and fail the test
	e.scenario(buildOK, rule{Match: `^ln-k-alpha-default `, Out: failStream("t/r", "TestBad"), Exit: 1})
	code := e.run("k", []string{"alpha"}, br)
	if code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("k"); !strings.Contains(v, "known (1): TestBad") {
		t.Fatalf("verdict:\n%s", v)
	}
}

func TestBaselineFallbackNote(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	b := &Baseline{Rev: "ffffffffffffffffffffffffffffffffffffffff", Suites: map[string]*SuiteBase{}}
	if _, err := SaveBaseline(filepath.Join(e.cfg.Out, "baselines"), b); err != nil {
		t.Fatal(err)
	}
	e.scenario(buildOK, rule{Match: `^ln-b-alpha-default `, Out: okStream("t/r", "TestA")})
	if code := e.run("b", []string{"alpha"}, br); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if !strings.Contains(e.out.String(), "baseline from ffffffffff") {
		t.Fatalf("output:\n%s", e.out.String())
	}
}

func TestRerunCap(t *testing.T) {
	e := newEnv(t)
	e.cfg.MaxReruns = 1
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	two := failEv("t/r", "TestA") + failEv("t/r", "TestB") + `{"Action":"fail","Package":"t/r"}` + "\n"
	e.scenario(buildOK,
		rule{Match: `^ln-cap-rr0 `, Out: rerun5pass("TestA")},
		rule{Match: `^ln-cap-alpha-default `, Out: two, Exit: 1})
	code := e.run("cap", []string{"alpha"}, br)
	v := e.verdict("cap")
	if code != ExitNew || !strings.Contains(v, "rerun cap reached") || !strings.Contains(v, "flaky (1)") {
		t.Fatalf("exit %d\n%s", code, v)
	}
}

func TestPackagePanicIsNew(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(buildOK, rule{Match: `^ln-p-alpha-default `, Exit: 2, Out: `{"Action":"output","Package":"t/r","Output":"panic: init exploded\n"}` + "\n" + `{"Action":"fail","Package":"t/r"}` + "\n"})
	if code := e.run("p", []string{"alpha"}, br); code != ExitNew {
		t.Fatalf("exit %d", code)
	}
	if v := e.verdict("p"); !strings.Contains(v, "package failure") || !strings.Contains(v, "init exploded") {
		t.Fatalf("verdict:\n%s", v)
	}
}

func TestBuildFailureExits2(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(rule{Match: `^ln-bf-build-default `, Exit: 1, Out: "# t\n./a.go:3:9: undefined: zzz\n" + "buildbox-gotest: exit=1 seconds=2\n"})
	code := e.run("bf", []string{"alpha"}, br)
	if code != ExitBuild {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("bf"); !strings.Contains(v, "BUILD/VET FAILED") || !strings.Contains(v, "undefined: zzz") {
		t.Fatalf("verdict:\n%s", v)
	}
	e.noWorktree("bf")
}

func TestVetFailureExits2(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(rule{Match: `^ln-vf-build-`, Out: trailerOK}, rule{Match: `^ln-vf-vet-default `, Exit: 1, Out: "./a.go:3:9: vet: bad printf\nremote-gotest: exit=1 seconds=2\n"})
	if code := e.run("vf", []string{"alpha"}, br); code != ExitBuild {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
}

func TestHostUnreachableExits4(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(buildOK, rule{Match: `^ln-h-alpha-default `, Exit: 255, Out: "ssh: connect to host buildbox port 22: timed out\n"})
	code := e.run("h", []string{"alpha"}, br)
	if code != ExitHost {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("h"); !strings.Contains(v, "buildbox") || !strings.Contains(v, "unreachable") {
		t.Fatalf("verdict must say which host:\n%s", v)
	}
}

func TestLaptopRefusalIsHostProblem(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(buildOK, rule{Match: `^ln-s-other-default `, Exit: 3, Out: "laptop-gotest: refusing: on battery\n"})
	if code := e.run("s", []string{"other"}, br); code != ExitHost {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("s"); !strings.Contains(v, "laptop") || !strings.Contains(v, "refusing") {
		t.Fatalf("verdict:\n%s", v)
	}
}

func TestConflictExits3AndCleansUp(t *testing.T) {
	e := newEnv(t)
	a := e.branch("one", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	b := e.branch("two", map[string]string{"a.go": "package t\n\nvar A = 3\n"})
	e.scenario(buildOK)
	code := e.run("x", []string{"alpha"}, a, b)
	if code != ExitConflict {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if !strings.Contains(e.out.String(), "a.go") {
		t.Fatalf("must name the conflicted file:\n%s", e.out.String())
	}
	e.noWorktree("x")
}

func TestNodeSuiteOnlyWhenChanged(t *testing.T) {
	e := newEnv(t)
	touchesGo := e.branch("gofeat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	touchesCf := e.branch("cffeat", map[string]string{"cf/src/x.js": "x\n"})
	e.scenario(rule{Match: `^node npmtest`, Out: "ok\n"})
	if code := e.run("w1", []string{"worker"}, touchesGo); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("w1"); !strings.Contains(v, "worker: skipped") {
		t.Fatalf("verdict:\n%s", v)
	}
	if code := e.run("w2", []string{"worker"}, touchesCf); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("w2"); !strings.Contains(v, "worker on desktop: ok") {
		t.Fatalf("verdict:\n%s", v)
	}
	e.scenario(rule{Match: `^node npmtest`, Out: "not ok 1 - the thing\n  AssertionError: nope\n", Exit: 1})
	if code := e.run("w3", []string{"worker"}, touchesCf); code != ExitNew {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("w3"); !strings.Contains(v, "not ok 1") {
		t.Fatalf("verdict:\n%s", v)
	}
}

func TestDryRunCreatesNothing(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.out.Reset()
	code := e.land.Run(context.Background(), RunOptions{Label: "d", Only: []string{"alpha"}, DryRun: true, Refs: []string{br}})
	if code != ExitClean || !strings.Contains(e.out.String(), "dry run") {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if _, err := os.Stat(e.cfg.Worktrees); err == nil {
		t.Fatal("dry run created the worktrees folder")
	}
	if _, err := os.Stat(e.cfg.Out); err == nil {
		t.Fatal("dry run created the output folder")
	}
}

func TestKeepAndExistingWorktree(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(buildOK, rule{Match: `^ln-kp-alpha-default `, Out: okStream("t/r", "TestA")})
	e.out.Reset()
	if code := e.land.Run(context.Background(), RunOptions{Label: "kp", Only: []string{"alpha"}, Keep: true, Refs: []string{br}}); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if _, err := os.Stat(filepath.Join(e.cfg.Worktrees, "land-kp", "a.go")); err != nil {
		t.Fatal("-keep must leave the worktree")
	}
	if code := e.run("kp", []string{"alpha"}, br); code != ExitUsage {
		t.Fatalf("existing worktree must refuse, exit %d", code)
	}
	if _, err := os.Stat(filepath.Join(e.cfg.Worktrees, "land-kp", "a.go")); err != nil {
		t.Fatal("refusal must not delete the existing worktree")
	}
}

func TestBadInputs(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	for name, c := range map[string]struct {
		label string
		only  []string
		refs  []string
	}{
		"bad label":  {"a b", nil, []string{br}},
		"long label": {strings.Repeat("x", 21), nil, []string{br}},
		"bad suite":  {"z", []string{"nope"}, []string{br}},
		"no refs":    {"z", nil, nil},
		"bad ref":    {"z", nil, []string{"doesnotexist"}},
	} {
		if code := e.run(c.label, c.only, c.refs...); code != ExitUsage {
			t.Errorf("%s: exit %d", name, code)
		}
	}
}

func TestBuildExcludePatternListsPackages(t *testing.T) {
	e := newEnv(t)
	write(t, filepath.Join(e.repo, "tmp", "x.go"), "package tmp\n")
	git(t, e.repo, "add", "-A")
	git(t, e.repo, "commit", "-q", "-m", "tmp pkg")
	e.baseSHA = git(t, e.repo, "rev-parse", "HEAD")
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(rule{Match: `^ln-ex-build-default build t$`, Out: trailerOK}, rule{Match: `^ln-ex-vet-default vet t$`, Out: trailerOK},
		rule{Match: `^ln-ex-alpha-default `, Out: okStream("t/r", "TestA")})
	if code := e.run("ex", []string{"alpha"}, br); code != ExitClean {
		t.Fatalf("the build must list packages without t/tmp; exit %d\n%s", code, e.out.String())
	}
}

func TestSlotsAreTakenForEveryRemoteCall(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	rec := &recordingSlots{inner: e.land.Slots}
	e.land.Slots = rec
	e.land.Ex.Slots = rec
	e.scenario(buildOK, rule{Match: `^ln-sl-alpha-default `, Out: okStream("t/r", "TestA")}, rule{Match: `^ln-sl-other-default `, Out: okStream("t/o", "TestB")})
	if code := e.run("sl", []string{"alpha", "other"}, br); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	got := strings.Join(rec.calls, ",")
	// build and vet on buildbox (2), alpha on buildbox, other on laptop
	if strings.Count(got, "buildbox/heavy") != 3 || strings.Count(got, "laptop/heavy") != 1 {
		t.Fatalf("slot calls: %s", got)
	}
	if rec.live != 0 {
		t.Fatalf("%d slots never released", rec.live)
	}
}

type recordingSlots struct {
	inner slots.Slots
	calls []string
	live  int
}

func (r *recordingSlots) Acquire(ctx context.Context, host, kind string) (func(), error) {
	rel, err := r.inner.Acquire(ctx, host, kind)
	if err == nil {
		r.calls = append(r.calls, host+"/"+kind)
		r.live++
		return func() { r.live--; rel() }, nil
	}
	return nil, err
}
