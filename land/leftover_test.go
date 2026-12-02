package land

import (
	"context"
	"foreman/config"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func deadPid(t *testing.T) int {
	t.Helper()
	c := exec.Command(os.Args[0], "-test.run=NONE")
	if err := c.Run(); err != nil {
		t.Fatal(err)
	}
	return c.Process.Pid
}

// keepWorktree leaves land-<label> behind through -keep (no owner file).
func keepWorktree(t *testing.T, e *env, label, br string) string {
	t.Helper()
	e.scenario(buildOK, rule{Match: `^ln-` + label + `-alpha-default `, Out: okStream("t/r", "TestA")})
	if code := e.land.Run(context.Background(), RunOptions{Label: label, Only: []string{"alpha"}, Keep: true, Refs: []string{br}}); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	wt := filepath.Join(e.cfg.Worktrees, "land-"+label)
	if _, err := os.Stat(ownerPath(wt)); err == nil {
		t.Fatal("a finished run left its owner file")
	}
	return wt
}

func TestLeftoverWorktreeOfADeadRunIsRemoved(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	wt := keepWorktree(t, e, "dd", br)
	// make it look like a crashed run: its owner file names a dead process
	if err := os.WriteFile(ownerPath(wt), []byte(`{"pid":`+strconv.Itoa(deadPid(t))+`}`), 0o644); err != nil {
		t.Fatal(err)
	}
	e.out.Reset()
	e.scenario(buildOK, rule{Match: `^ln-dd-alpha-default `, Out: okStream("t/r", "TestA")})
	if code := e.land.Run(context.Background(), RunOptions{Label: "dd", Only: []string{"alpha"}, Refs: []string{br}}); code != ExitClean {
		t.Fatalf("a dead run's leftover must be reclaimed: exit %d\n%s", code, e.out.String())
	}
	if !strings.Contains(e.out.String(), "is gone; removing it") {
		t.Errorf("no notice: %s", e.out.String())
	}
	if _, err := os.Lstat(wt); err == nil {
		t.Error("the worktree stays after the run")
	}
	if _, err := os.Lstat(ownerPath(wt)); err == nil {
		t.Error("the owner file stays after a clean run")
	}
}

func TestLeftoverWorktreeOfALiveRunOrWithoutOwnerIsRefused(t *testing.T) {
	e := newEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	wt := keepWorktree(t, e, "lv", br)
	// no owner file: refused (the -keep case)
	if code := e.run("lv", []string{"alpha"}, br); code != ExitUsage {
		t.Fatalf("no owner file: exit %d", code)
	}
	// owner is this live process: refused
	if err := os.WriteFile(ownerPath(wt), []byte(`{"pid":`+strconv.Itoa(os.Getpid())+`}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if code := e.run("lv", []string{"alpha"}, br); code != ExitUsage {
		t.Fatalf("live owner: exit %d", code)
	}
	// unreadable owner: refused
	os.WriteFile(ownerPath(wt), []byte(`not json`), 0o644)
	if code := e.run("lv", []string{"alpha"}, br); code != ExitUsage {
		t.Fatalf("bad owner: exit %d", code)
	}
	if _, err := os.Stat(filepath.Join(wt, "a.go")); err != nil {
		t.Fatal("a refused run deleted the worktree")
	}
}

func TestChangedTestNamesWithOddCharactersAreRefused(t *testing.T) {
	for _, n := range []string{"a b.test.js", "x&calc.test.js", "x%PATH%.test.js", "x^y.test.js", "x;y.js", "x$y.js", "x'y.js", "é.test.js"} {
		if len(badTestNames([]string{n})) != 1 {
			t.Errorf("%q must be refused", n)
		}
	}
	for _, n := range []string{"src/a-b_c.test.js", "a.1/b.js"} {
		if len(badTestNames([]string{n})) != 0 {
			t.Errorf("%q must pass", n)
		}
	}
	e := newEnv(t)
	s := e.cfg.Suites["worker"]
	s.Steps = []config.Step{{Name: "test", Cmd: s.Steps[0].Cmd, AppendChangedTests: true, TestFilePattern: `\.test\.js$`}}
	e.cfg.Suites["worker"] = s
	p := &plan{WT: t.TempDir(), Changed: []string{"cf/src/a&b.test.js"}}
	r := e.land.runNodeSuite(context.Background(), p, "worker", t.TempDir())
	if r.Outcome.OK || len(r.Findings) != 1 || !strings.Contains(strings.Join(r.Findings[0].Lines, " "), "refused") {
		t.Fatalf("a name with & must be refused: %+v", r)
	}
}
