package review

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"foreman/internal/pidlive"
	"foreman/slots"
)

func TestClassify(t *testing.T) {
	r := Reviewer{Name: "x", HoldExit: []int{5}, HoldText: []string{"QUOTA", "[1308]"}, OkExit: []int{7}}
	plain := Reviewer{Name: "y"}
	cases := []struct {
		name     string
		r        Reviewer
		code     int
		out      string
		timedOut bool
		state    string
		msgHas   string
	}{
		{"ok", r, 0, "x", false, OutDone, ""},
		{"extra ok exit", r, 7, "x", false, OutDone, ""},
		{"hold exit", r, 5, "try later", false, OutQuota, "exit 5"},
		{"hold text on another exit", r, 3, "error [1308] usage limit", false, OutQuota, "1308"},
		{"hold text, first matching line", r, 3, "a\nthe QUOTA is gone\nb", false, OutQuota, "the QUOTA is gone"},
		{"other failure", r, 3, "a\nb\nboom", false, OutFailed, "exit 3"},
		{"no hold settings: exit 5 fails", plain, 5, "QUOTA", false, OutFailed, "exit 5"},
		{"deadline", r, -1, "", true, OutTimedOut, "time limit"},
	}
	for _, c := range cases {
		st, msg := Classify(c.r, c.code, c.out, c.timedOut)
		if st != c.state || !strings.Contains(msg, c.msgHas) {
			t.Errorf("%s: got %q %q, want %q containing %q", c.name, st, msg, c.state, c.msgHas)
		}
	}
}

func TestTextAfterMarker(t *testing.T) {
	got, ok := textAfterMarker("pre\r\n---\r\nreport line\r\nmore\r\n", "---")
	if !ok || got != "report line\nmore" {
		t.Errorf("got %q %v", got, ok)
	}
	if _, ok := textAfterMarker("no separator\n", "---"); ok {
		t.Error("found a separator that is not there")
	}
	if got, ok := textAfterMarker("a\n---\n", "---"); !ok || got != "" {
		t.Errorf("empty report: %q %v", got, ok)
	}
	// the marker is the LAST one: an earlier one belongs to the launcher's own lines
	if got, _ := textAfterMarker("wt a\n---\nwt b\n---\nthe report\n", "---"); got != "the report" {
		t.Errorf("last separator: %q", got)
	}
	// no marker set: the whole output
	if got, ok := textAfterMarker("one\ntwo\n", ""); !ok || got != "one\ntwo" {
		t.Errorf("no marker: %q %v", got, ok)
	}
	// a launcher that prints one JSON object
	if got, _ := textAfterMarker("wt\n---\n{\"type\":\"result\",\"result\":\"### P2-1 - x (a.go:1)\\nbody\",\"cost\":1}\n", "---"); got != "### P2-1 - x (a.go:1)\nbody" {
		t.Errorf("json result: %q", got)
	}
	if got, _ := textAfterMarker("wt\n---\n{\"result\":3}\n", "---"); got != "{\"result\":3}" {
		t.Errorf("a non-string result is raw text: %q", got)
	}
}

func TestFindReports(t *testing.T) {
	dir := t.TempDir()
	rp := filepath.Join(dir, "r.md")

	out := Reviewer{Name: "o", Report: ReportStdout, ReportMarker: "---"}
	reps, msg := findReports(out, rp, "x\n---\n### P3-1 - t (a.go:1)\n")
	if len(reps) != 1 || msg != "" {
		t.Fatalf("stdout: %v %q", reps, msg)
	}
	if b, _ := os.ReadFile(reps[0]); !strings.Contains(string(b), "P3-1") {
		t.Errorf("stdout report content: %q", b)
	}
	if reps, msg := findReports(out, rp, "no marker"); len(reps) != 0 || msg == "" {
		t.Errorf("stdout without the marker: %v %q", reps, msg)
	}
	if reps, msg := findReports(out, rp, "x\n---\n"); len(reps) != 0 || msg == "" {
		t.Errorf("stdout empty: %v %q", reps, msg)
	}

	file := Reviewer{Name: "f"}
	fp := filepath.Join(dir, "f.md")
	if reps, msg := findReports(file, fp, ""); len(reps) != 0 || !strings.Contains(msg, "wrote no report") {
		t.Errorf("file reviewer, nothing written: %v %q", reps, msg)
	}
	os.WriteFile(fp, nil, 0o644)
	if reps, msg := findReports(file, fp, ""); len(reps) != 0 || !strings.Contains(msg, "empty") {
		t.Errorf("file reviewer, empty file: %v %q", reps, msg)
	}
	os.WriteFile(fp, []byte("## P1\nNone.\n"), 0o644)
	if reps, _ := findReports(file, fp, ""); len(reps) != 1 || reps[0] != fp {
		t.Errorf("file reviewer: %v", reps)
	}
	// a directory is not a report
	if reps, _ := findReports(file, dir, ""); len(reps) != 0 {
		t.Errorf("a directory was taken for a report: %v", reps)
	}
}

// planned makes a plan under name for grade G1 and returns it.
func planned(t *testing.T, s Settings, repo, base, head, name, grade string, busy ...string) *PlanFile {
	t.Helper()
	if _, err := Plan(s, PlanOptions{Name: name, Range: base + ".." + head, Grade: grade, Busy: busy}, time.Now()); err != nil {
		t.Fatal(err)
	}
	p, err := LoadPlan(s, name)
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestExecJobTimeoutKillsAndClassifies(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	p := planned(t, s, repo, base, head, "tmo", "G1")
	oldT := jobTimeout
	jobTimeout = 300 * time.Millisecond
	defer func() { jobTimeout = oldT }()
	t.Setenv("FM3_OUT", "sleep")
	start := time.Now()
	res, err := ExecJob(s, p, "rev-a")
	if err != nil {
		t.Fatal(err)
	}
	if res.State != OutTimedOut {
		t.Errorf("state %q, want %q", res.State, OutTimedOut)
	}
	if time.Since(start) > 20*time.Second {
		t.Error("the launch was not killed at the deadline")
	}
}

func TestExecJobHoldsAndFailures(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	p := planned(t, s, repo, base, head, "holds", "G1")

	// A launch that exits with the reviewer's holdExit code is a hold.
	t.Setenv("FM3_OUT", "quota")
	res, err := ExecJob(s, p, "rev-a")
	if err != nil || res.State != OutQuota || !strings.Contains(res.Message, "QUOTA") {
		t.Errorf("hold exit: %v %+v", err, res)
	}
	os.Unsetenv("FM3_OUT")

	// A launch that fails with another code is a failure with its tail.
	t.Setenv("FM3_FILE", "fail")
	res, err = ExecJob(s, p, "rev-b")
	if err != nil || res.State != OutFailed || !strings.Contains(res.Message, "bad request") {
		t.Errorf("failure: %v %+v", err, res)
	}
	os.Unsetenv("FM3_FILE")

	// A file reviewer that wrote its report is done, and the report is found.
	res, err = ExecJob(s, p, "rev-b")
	if err != nil || res.State != OutDone || len(res.Reports) != 1 {
		t.Fatalf("file reviewer: %v %+v", err, res)
	}
	if b, _ := os.ReadFile(res.Reports[0]); !strings.Contains(string(b), "Check skipped") {
		t.Errorf("report content: %q", b)
	}

	// A hold file ends the job at once, without launching anything.
	holdOn(t, s, "rev-b")
	t.Setenv("FM3_FILE", "fail")
	res, err = ExecJob(s, p, "rev-b")
	if err != nil || res.State != OutQuota || !strings.Contains(res.Message, "hold file present") {
		t.Errorf("hold file: %v %+v", err, res)
	}

	// A reviewer the plan or the settings does not know is an error.
	if _, err := ExecJob(s, p, "rev-c"); err == nil {
		t.Error("a reviewer that is not in the plan was run")
	}
	if _, err := ExecJob(s, p, "nobody"); err == nil {
		t.Error("an unknown reviewer was run")
	}
}

func TestExpandArgvIsOnePass(t *testing.T) {
	r := Reviewer{Argv: []string{"run", "--brief={brief}", "{repo}", "{brief}{head}"}}
	got := expandArgv(r, map[string]string{"brief": "a{head}b", "repo": "/r", "head": "H"})
	want := []string{"run", "--brief=a{head}b", "/r", "a{head}bH"}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("arg %d: %q, want %q", i, got[i], want[i])
		}
	}
}

func readTrace(t *testing.T, path string) []string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return strings.Fields(strings.ReplaceAll(string(b), " ", "_"))
}

// The fake launcher end to end: two review sets, and rev-a has one slot. Set
// A's reviewers all start at once; set B's rev-a job queues behind A's and
// starts only when A's ends; --wait on B collects.
func TestRunQueueWaitCollectEndToEnd(t *testing.T) {
	repo, base, head := testRepo(t)
	s, sp := testSettings(t, repo)
	oldSelf, oldPoll := SelfCmd, pollEvery
	SelfCmd, pollEvery = fakeSelfCmd, 100*time.Millisecond
	defer func() { SelfCmd, pollEvery = oldSelf, oldPoll }()
	trace := filepath.Join(t.TempDir(), "trace.txt")
	t.Setenv("FM3_TRACE", trace)
	t.Setenv("FM3_SLEEP_MS", "1500")

	planned(t, s, repo, base, head, "set-a", "G1")
	// Set B is planned while A is not launched yet, so rev-a is free; the
	// second half is forced onto rev-c to give the two sets different shapes.
	planned(t, s, repo, base, head, "set-b", "G1", "rev-b")

	var out strings.Builder
	if err := Run(s, sp, "set-a", false, &out); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "launched") {
		t.Errorf("run output: %q", out.String())
	}
	waitRunning(t, s, "set-a", "rev-a")
	if err := Run(s, sp, "set-a", false, &out); err == nil {
		t.Error("launching the same set twice was accepted")
	}

	out.Reset()
	if err := Run(s, sp, "set-b", true, &out); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "queued") {
		t.Errorf("B's rev-a should be queued behind A's: %q", out.String())
	}
	if !strings.Contains(out.String(), "triage:") {
		t.Errorf("--wait should end with collect: %q", out.String())
	}
	tr := strings.Join(readTrace(t, trace), " ")
	if tr != "start_set-a-rev-a end_set-a-rev-a start_set-b-rev-a end_set-b-rev-a" {
		t.Errorf("one-slot jobs overlapped or ran out of order: %q", tr)
	}

	// A: wait for its other reviewer, then collect.
	deadline := time.Now().Add(30 * time.Second)
	for {
		m, _ := Refresh(s, "set-a")
		if allTerminal(m) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("set A did not finish: %+v", m)
		}
		time.Sleep(100 * time.Millisecond)
	}
	out.Reset()
	res, err := Collect(s, "set-a", &out)
	if err != nil {
		t.Fatal(err)
	}
	if res.Outcomes["rev-a"] != OutDone || res.Outcomes["rev-b"] != OutDone {
		t.Errorf("outcomes: %v", res.Outcomes)
	}
	if res.Raw != 2 || res.Merged != 1 {
		t.Errorf("both found the same issue: raw %d merged %d, want 2 and 1", res.Raw, res.Merged)
	}
	tb, _ := os.ReadFile(res.Triage)
	for _, want := range []string{"| rev-a | done |", "rev-a (P3-1)", "rev-b (P3)", "Check skipped"} {
		if !strings.Contains(string(tb), want) {
			t.Errorf("triage.md lacks %q:\n%s", want, tb)
		}
	}

	// B: rev-a and rev-c.
	mb, _ := LoadManifest(s, "set-b")
	if len(mb.Jobs) != 2 || mb.Jobs[0].Reviewer != "rev-a" || mb.Jobs[0].State != OutDone {
		t.Errorf("set B: %+v", mb.Jobs)
	}

	out.Reset()
	if err := Status(s, &out); err != nil || !strings.Contains(out.String(), "set-a") || !strings.Contains(out.String(), "done") {
		t.Errorf("status: %v %q", err, out.String())
	}
	if _, err := Collect(s, "nothing-here", &out); err == nil {
		t.Error("collect on an unlaunched set succeeded")
	}
}

func TestRunWithNoReviewersLaunchesNothing(t *testing.T) {
	repo, base, head := testRepo(t)
	s, sp := testSettings(t, repo)
	planned(t, s, repo, base, head, "empty-set", "G3")
	var out strings.Builder
	if err := Run(s, sp, "empty-set", false, &out); err != nil || !strings.Contains(out.String(), "nothing to launch") {
		t.Errorf("%v %q", err, out.String())
	}
	if m, _ := LoadManifest(s, "empty-set"); m != nil {
		t.Error("a manifest was written for a set with no reviewers")
	}
}

func TestRunRefusesWithoutSlotsOrWithUnknownReviewer(t *testing.T) {
	repo, base, head := testRepo(t)
	s, sp := testSettings(t, repo)
	planned(t, s, repo, base, head, "refuse-a", "G1")
	noSlots := s
	noSlots.SlotsDir = ""
	if err := Run(noSlots, sp, "refuse-a", false, io.Discard); err == nil || !strings.Contains(err.Error(), "slot folder") {
		t.Errorf("no slot folder: %v", err)
	}
	// The settings lose a reviewer the plan names.
	fewer := s
	fewer.Reviewers = fewer.Reviewers[1:]
	if err := Run(fewer, sp, "refuse-a", false, io.Discard); err == nil || !strings.Contains(err.Error(), "rev-a") {
		t.Errorf("unknown reviewer: %v", err)
	}
	if m, _ := LoadManifest(s, "refuse-a"); m != nil {
		t.Error("a manifest was written by a refused run")
	}
}

func TestRefreshMarksDeadJobFailed(t *testing.T) {
	repo, _, _ := testRepo(t)
	s, _ := testSettings(t, repo)
	os.MkdirAll(Dir(s, "dead"), 0o755)
	m := &Manifest{Name: "dead", Jobs: []Job{{Reviewer: "rev-c", State: StRunning, Pid: 0}}}
	if err := saveManifest(s, m); err != nil {
		t.Fatal(err)
	}
	got, err := Refresh(s, "dead")
	if err != nil || got.Jobs[0].State != OutFailed {
		t.Errorf("%v %+v", err, got)
	}
}

// waitRunning waits until the set's job of a reviewer holds its slot.
func waitRunning(t *testing.T, s Settings, name, reviewer string) {
	t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for {
		m, err := Refresh(s, name)
		if err != nil {
			t.Fatal(err)
		}
		for _, j := range m.Jobs {
			if j.Reviewer == reviewer && j.State == StRunning {
				return
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s: the %s job never started running: %+v", name, reviewer, m.Jobs)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// Many writers of one jobs.json under the set lock lose no update.
func TestManifestUpdatesAreNotLost(t *testing.T) {
	repo, _, _ := testRepo(t)
	s, _ := testSettings(t, repo)
	writeTestManifest(t, s, "lost-set", []Job{{Reviewer: "rev-c", State: StPlanned}})
	// The test is about lost updates, not speed: on a loaded machine 40 writers
	// queued on one lock can take longer than the production wait.
	setLockWait = 2 * time.Minute
	defer func() { setLockWait = 30 * time.Second }()
	const n = 40
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, err := updateManifest(s, "lost-set", func(m *Manifest) (bool, error) {
				m.Jobs[0].Exit++
				return true, nil
			})
			if err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	m, err := LoadManifest(s, "lost-set")
	if err != nil || m.Jobs[0].Exit != n {
		t.Fatalf("lost updates: %+v %v, want %d", m, err, n)
	}
}

// A running job whose pid is alive but belongs to a process that started at
// another time is a reused pid: the job is gone.
func TestRefreshUsesStartTimeNotJustPid(t *testing.T) {
	repo, _, _ := testRepo(t)
	s, _ := testSettings(t, repo)
	stamp, ok := pidlive.Stamp(os.Getpid())
	if !ok {
		t.Skip("no process start time on this platform")
	}
	writeTestManifest(t, s, "reuse-a", []Job{{Reviewer: "rev-c", State: StRunning, Pid: os.Getpid(), PidStart: stamp}})
	writeTestManifest(t, s, "reuse-b", []Job{{Reviewer: "rev-c", State: StRunning, Pid: os.Getpid(), PidStart: stamp + 99999}})
	if m, _ := Refresh(s, "reuse-a"); m.Jobs[0].State != StRunning {
		t.Errorf("a live job with its own start time must stay running: %+v", m.Jobs[0])
	}
	if m, _ := Refresh(s, "reuse-b"); m.Jobs[0].State != OutFailed {
		t.Errorf("a reused pid must fail the job: %+v", m.Jobs[0])
	}
}

// An unreadable jobs.json is an error from Refresh, never an empty manifest.
func TestRefreshUnreadableManifestIsAnError(t *testing.T) {
	repo, _, _ := testRepo(t)
	s, _ := testSettings(t, repo)
	writeTestManifest(t, s, "bad-set", []Job{{Reviewer: "rev-c", State: StRunning, Pid: os.Getpid()}})
	os.WriteFile(manifestPath(s, "bad-set"), []byte("{nope"), 0o644)
	if m, err := Refresh(s, "bad-set"); err == nil {
		t.Fatalf("an unreadable manifest was accepted: %+v", m)
	}
}

// A job waits for its reviewer's slot, then runs.
func TestJobWaitsForTheSlot(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	slotPoll = 50 * time.Millisecond
	defer func() { slotPoll = 2 * time.Second }()
	p := planned(t, s, repo, base, head, "slot-a", "G1")
	rel, err := slots.NewFile(s.SlotsDir, map[string]map[string]int{"rev-a": {slotKind: 1}}, "other holder", nil).Acquire(context.Background(), "rev-a", slotKind)
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("FM3_TRACE", filepath.Join(t.TempDir(), "tr.txt"))
	done := make(chan *Job, 1)
	go func() { res, _ := ExecJob(s, p, "rev-a"); done <- res }()
	select {
	case <-done:
		t.Fatal("the job ran while another process held the slot")
	case <-time.After(600 * time.Millisecond):
	}
	rel()
	select {
	case res := <-done:
		if res == nil || res.State != OutDone {
			t.Fatalf("after the slot freed: %+v", res)
		}
	case <-time.After(15 * time.Second):
		t.Fatal("the job never ran after the slot freed")
	}
}

func TestHoldStartedDuringTheSlotWaitStopsTheLaunch(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	hold := filepath.Join(t.TempDir(), "hold.json")
	for i := range s.Reviewers {
		if s.Reviewers[i].Name == "rev-a" {
			s.Reviewers[i].HoldFile = hold
		}
	}
	slotPoll = 50 * time.Millisecond
	defer func() { slotPoll = 2 * time.Second }()
	p := planned(t, s, repo, base, head, "slot-hold", "G1")
	rel, err := slots.NewFile(s.SlotsDir, map[string]map[string]int{"rev-a": {slotKind: 1}}, "other holder", nil).Acquire(context.Background(), "rev-a", slotKind)
	if err != nil {
		t.Fatal(err)
	}
	trace := filepath.Join(t.TempDir(), "tr.txt")
	t.Setenv("FM3_TRACE", trace)
	done := make(chan *Job, 1)
	go func() { res, _ := ExecJob(s, p, "rev-a"); done <- res }()
	time.Sleep(300 * time.Millisecond)
	if err := os.WriteFile(hold, []byte("{}"), 0o644); err != nil {
		t.Fatal(err)
	}
	rel()
	select {
	case res := <-done:
		if res == nil || res.State != OutQuota {
			t.Fatalf("a hold that began during the slot wait must stop the launch: %+v", res)
		}
	case <-time.After(15 * time.Second):
		t.Fatal("the job never finished after the slot freed")
	}
	if b, err := os.ReadFile(trace); err == nil && len(b) > 0 {
		t.Fatalf("the reviewer was launched despite the hold: %q", b)
	}
}

func TestCollectRefusesAnInvalidName(t *testing.T) {
	s, _ := testSettings(t, t.TempDir())
	for _, n := range []string{"", "..", "../x", "a/b", "A_b", "x y"} {
		if _, err := Collect(s, n, io.Discard); err == nil {
			t.Errorf("Collect(%q) must refuse", n)
		}
	}
}
