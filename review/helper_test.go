package review

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// TestMain doubles as the fake launcher and as the background `_exec` process:
// the test binary re-runs itself with "__rdexec" or "__fake".
func TestMain(m *testing.M) {
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "__rdexec":
			slotPoll = 100 * time.Millisecond
			os.Exit(ExecMain(os.Args[2:], os.Stderr))
		case "__fake":
			os.Exit(fakeMain(os.Args[2:]))
		}
	}
	os.Exit(m.Run())
}

func appendTrace(line string) {
	if tp := os.Getenv("FM3_TRACE"); tp != "" {
		f, err := os.OpenFile(tp, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
		if err == nil {
			fmt.Fprintln(f, line)
			f.Close()
		}
	}
}

// fakeMain is the stand-in for a reviewer's launch command. Behaviour comes
// from FM3_* environment variables.
//
//	__fake out <label>    prints the report to stdout after a "---" line
//	__fake file <report>  writes the report to the given file
func fakeMain(args []string) int {
	mode, arg := args[0], args[1]
	switch mode {
	case "out":
		appendTrace("start " + arg)
		if ms, _ := strconv.Atoi(os.Getenv("FM3_SLEEP_MS")); ms > 0 {
			time.Sleep(time.Duration(ms) * time.Millisecond)
		}
		appendTrace("end " + arg)
		switch os.Getenv("FM3_OUT") {
		case "quota":
			fmt.Println("QUOTA hold: try again later")
			return 5
		case "sleep":
			time.Sleep(time.Minute)
		}
		fmt.Println("launcher noise line")
		fmt.Println("---")
		fmt.Println("### P3-1 - Check skipped in the catch-up path (pkg/x/a.go:100)")
		fmt.Println("The value is not compared. See `pkg/x/a.go:100`.")
		return 0
	case "file":
		if os.Getenv("FM3_FILE") == "fail" {
			fmt.Println("bad request")
			return 3
		}
		body := "## P3\n- **Check skipped in the catch-up path (a.go:104).** body\n"
		if err := os.WriteFile(arg, []byte(body), 0o644); err != nil {
			return 1
		}
		return 0
	}
	return 2
}

func fakeSelfCmd(args ...string) *exec.Cmd {
	exe, _ := os.Executable()
	return exec.Command(exe, append([]string{"__rdexec"}, args[2:]...)...)
}

// testRepo makes a git repo with two commits and returns it with both SHAs.
func testRepo(t *testing.T) (dir, base, head string) {
	t.Helper()
	dir = t.TempDir()
	run := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"}, args...)...)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	run("init", "-q")
	if err := os.WriteFile(filepath.Join(dir, "a.go"), []byte("package a\n\nfunc f() int { return 1 }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	run("add", "-A")
	run("commit", "-q", "-m", "one")
	base = run("rev-parse", "HEAD")
	if err := os.WriteFile(filepath.Join(dir, "a.go"), []byte("package a\n\nfunc f() int { return 2 }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "b.go"), []byte("package a\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	run("add", "-A")
	run("commit", "-q", "-m", "two")
	head = run("rev-parse", "HEAD")
	return
}

// testSettings builds settings in a temp dir and writes them to a file. The
// reviewers are:
//
//	rev-a  one slot, worktree, hold file, reports on stdout after "---"
//	rev-b  four slots, hold file, reports to the {report} file
//	rev-c  four slots, no hold file, reports to the {report} file, path lines stripped
//
// Routes: G1 = [[rev-a],[rev-b,rev-c]] and G2 = [[rev-a,rev-b],[rev-b]], G3 = [].
func testSettings(t *testing.T, repo string) (Settings, string) {
	t.Helper()
	root := t.TempDir()
	tpl := filepath.Join(root, "template.md")
	if err := os.WriteFile(tpl, []byte("TEMPLATE RULES: cite file and line.\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	exe, _ := os.Executable()
	s := Settings{
		OutRoot: filepath.Join(root, "out"), DefaultRepo: repo, Template: tpl,
		JobTimeoutMinutes: 1, PollSeconds: 1,
		Reviewers: []Reviewer{
			{Name: "rev-a", Argv: []string{exe, "__fake", "out", "{name}"}, Slots: 1, Worktree: true,
				HoldFile: filepath.Join(root, "rev-a-hold"), Report: ReportStdout, ReportMarker: "---",
				HoldExit: []int{5}, HoldText: []string{"QUOTA"}},
			{Name: "rev-b", Argv: []string{exe, "__fake", "file", "{report}", "{brief}"}, Slots: 4,
				HoldFile: filepath.Join(root, "rev-b-hold"), HoldExit: []int{5}},
			{Name: "rev-c", Argv: []string{exe, "__fake", "file", "{report}", "{diff}"}, Slots: 4, StripPathLines: true},
		},
		Routes: map[string][][]string{
			"G1": {{"rev-a"}, {"rev-b", "rev-c"}},
			"G2": {{"rev-a", "rev-b"}, {"rev-b"}},
			"G3": {},
		},
		SlotsDir: filepath.Join(root, "slots"),
	}
	sp := filepath.Join(root, "review.json")
	if err := writeJSON(sp, s); err != nil {
		t.Fatal(err)
	}
	return s, sp
}

// writeTestManifest writes a jobs.json for a set directly.
func writeTestManifest(t *testing.T, s Settings, name string, jobs []Job) {
	t.Helper()
	if err := os.MkdirAll(Dir(s, name), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writeJSON(manifestPath(s, name), &Manifest{Name: name, Jobs: jobs}); err != nil {
		t.Fatal(err)
	}
}

// holdOn creates a reviewer's hold file.
func holdOn(t *testing.T, s Settings, reviewer string) {
	t.Helper()
	r, _ := s.Reviewer(reviewer)
	if err := os.WriteFile(r.HoldFile, []byte("held"), 0o644); err != nil {
		t.Fatal(err)
	}
}
