package worker

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"foreman/internal/lockfile"
	"foreman/queue"
)

// TestMain makes the test binary double as a fake foreman: Command below runs
// it as "<test binary> -fake <subcommand> args...". No real land ever runs.
func TestMain(m *testing.M) {
	if len(os.Args) > 2 && os.Args[1] == "-fake" {
		os.Exit(fake(os.Args[2:]))
	}
	os.Exit(m.Run())
}

func fake(a []string) int {
	switch a[0] {
	case "ok":
		os.Stdout.WriteString("fake ok " + strings.Join(a[1:], " ") + "\n")
		return 0
	case "fail":
		os.Stderr.WriteString("fake failing\n")
		n, _ := strconv.Atoi(a[1])
		return n
	case "softstop", "deaf":
		return fakeStop(a[0], a[1])
	case "sleep":
		ms, _ := strconv.Atoi(a[1])
		time.Sleep(time.Duration(ms) * time.Millisecond)
		return 0
	case "conc": // conc DIR MS: record how many fakes run at once
		dir, ms := a[1], 0
		ms, _ = strconv.Atoi(a[2])
		mine := filepath.Join(dir, strconv.Itoa(os.Getpid()))
		os.WriteFile(mine, nil, 0o644)
		ents, _ := os.ReadDir(dir)
		n := len(ents)
		if b, err := os.ReadFile(filepath.Join(dir, "..", "max")); err == nil {
			if old, _ := strconv.Atoi(string(b)); old > n {
				n = old
			}
		}
		os.WriteFile(filepath.Join(dir, "..", "max"), []byte(strconv.Itoa(n)), 0o644)
		time.Sleep(time.Duration(ms) * time.Millisecond)
		os.Remove(mine)
		return 0
	}
	return 99
}

func fakeCommand(args []string) (*exec.Cmd, error) {
	return exec.Command(os.Args[0], append([]string{"-fake"}, args...)...), nil
}

func newWorker(t *testing.T) *Worker {
	out := t.TempDir()
	w := New(out, map[string]map[string]int{"desktop": {"gotest": 3}}, nil)
	w.Command = fakeCommand
	w.Once = true
	w.Poll = 10 * time.Millisecond
	return w
}

func add(t *testing.T, w *Worker, id string, args ...string) {
	t.Helper()
	if _, err := w.Store.Add(queue.Job{ID: id, Args: args, Enqueued: time.Now().UTC().Add(time.Duration(len(id)) * time.Nanosecond)}); err != nil {
		t.Fatal(err)
	}
	time.Sleep(2 * time.Millisecond) // distinct enqueue times
}

func deadPID(t *testing.T) int {
	c := exec.Command(os.Args[0], "-test.run=NONE")
	if err := c.Run(); err != nil {
		t.Fatal(err)
	}
	return c.Process.Pid
}

func ids(t *testing.T, w *Worker, state string) string {
	l, err := w.Store.List(state)
	if err != nil {
		t.Fatal(err)
	}
	var s []string
	for _, j := range l {
		s = append(s, j.ID)
	}
	return strings.Join(s, ",")
}

func TestDoneAndFailedMovesWithExitCodeAndLog(t *testing.T) {
	w := newWorker(t)
	add(t, w, "good", "ok", "hello")
	add(t, w, "bad", "fail", "7")
	add(t, w, "unknown", "nosuchfake")
	if err := w.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := ids(t, w, queue.Done); got != "good" {
		t.Fatalf("done = %q", got)
	}
	if got := ids(t, w, queue.Failed); got != "bad,unknown" {
		t.Fatalf("failed = %q", got)
	}
	if ids(t, w, queue.Pending) != "" || ids(t, w, queue.Running) != "" {
		t.Fatal("pending and running must be empty after a drain")
	}
	bad, _ := w.Store.Read(queue.Failed, "bad")
	if bad.ExitCode == nil || *bad.ExitCode != 7 || bad.Started == nil || bad.Finished == nil || bad.WorkerPID != os.Getpid() {
		t.Fatalf("failed job record wrong: %+v", bad)
	}
	un, _ := w.Store.Read(queue.Failed, "unknown")
	if un.ExitCode == nil || *un.ExitCode != 99 {
		t.Fatalf("exit code 99 expected: %+v", un)
	}
	good, _ := w.Store.Read(queue.Done, "good")
	if good.ExitCode == nil || *good.ExitCode != 0 {
		t.Fatalf("done job exit code: %+v", good)
	}
	b, _ := os.ReadFile(w.Store.LogPath("good"))
	if !strings.Contains(string(b), "fake ok hello") {
		t.Fatalf("log = %q", b)
	}
	b, _ = os.ReadFile(w.Store.LogPath("bad"))
	if !strings.Contains(string(b), "fake failing") {
		t.Fatalf("stderr missing from log: %q", b)
	}
}

func TestOnceDrainsAndOldestFirst(t *testing.T) {
	w := newWorker(t)
	w.Max = 1
	var log bytes.Buffer
	w.Log = &log
	add(t, w, "first", "ok")
	add(t, w, "second1", "ok")
	add(t, w, "third", "ok")
	done := make(chan error, 1)
	go func() { done <- w.Run(context.Background()) }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(20 * time.Second):
		t.Fatal("-once did not exit after draining")
	}
	s := log.String()
	i1, i2, i3 := strings.Index(s, "job first started"), strings.Index(s, "job second1 started"), strings.Index(s, "job third started")
	if i1 < 0 || !(i1 < i2 && i2 < i3) {
		t.Fatalf("jobs not started oldest first:\n%s", s)
	}
	if ids(t, w, queue.Done) != "first,second1,third" {
		t.Fatalf("done = %q", ids(t, w, queue.Done))
	}
}

func TestOnceWithEmptyQueueExitsAtOnce(t *testing.T) {
	w := newWorker(t)
	if err := w.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func TestMaxConcurrency(t *testing.T) {
	w := newWorker(t)
	w.Max = 2
	dir := filepath.Join(w.Out, "conc", "live")
	os.MkdirAll(dir, 0o755)
	for _, id := range []string{"c1", "c2", "c3", "c4"} {
		add(t, w, id, "conc", dir, "300")
	}
	if err := w.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(filepath.Join(w.Out, "conc", "max"))
	if string(b) != "2" {
		t.Fatalf("max concurrent jobs = %q, want 2", b)
	}
	if ids(t, w, queue.Done) != "c1,c2,c3,c4" {
		t.Fatalf("done = %q", ids(t, w, queue.Done))
	}
}

func TestRecoveryOfJobLeftRunningByDeadWorker(t *testing.T) {
	w := newWorker(t)
	add(t, w, "orphan", "ok")
	if err := w.Store.Move(queue.Pending, queue.Running, "orphan"); err != nil {
		t.Fatal(err)
	}
	j, _ := w.Store.Read(queue.Running, "orphan")
	now := time.Now().UTC()
	j.Started, j.WorkerPID = &now, deadPID(t)
	w.Store.Rewrite(queue.Running, j)
	// the dead worker's lock is still there
	dead := `{"pid":` + strconv.Itoa(j.WorkerPID) + `,"started":"2026-01-01T00:00:00Z","label":"worker","token":"t"}`
	os.WriteFile(LockPath(w.Out), []byte(dead), 0o644)

	if err := w.recover(); err != nil {
		t.Fatal(err)
	}
	if ids(t, w, queue.Pending) != "orphan" || ids(t, w, queue.Running) != "" {
		t.Fatalf("recovery left pending=%q running=%q", ids(t, w, queue.Pending), ids(t, w, queue.Running))
	}
	back, _ := w.Store.Read(queue.Pending, "orphan")
	if back.Started != nil || back.WorkerPID != 0 {
		t.Fatalf("recovered job keeps its old start: %+v", back)
	}
	// and a full run, with the stale worker lock reclaimed, finishes it
	var log bytes.Buffer
	w.Log = &log
	if err := w.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if ids(t, w, queue.Done) != "orphan" {
		t.Fatalf("done = %q", ids(t, w, queue.Done))
	}
	if !strings.Contains(log.String(), "reclaimed stale lock") {
		t.Fatalf("stale worker lock not reclaimed: %s", log.String())
	}
}

func TestStartRecoversRunningJobBeforeWorking(t *testing.T) {
	w := newWorker(t)
	add(t, w, "orphan2", "ok")
	w.Store.Move(queue.Pending, queue.Running, "orphan2")
	if err := w.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if ids(t, w, queue.Done) != "orphan2" {
		t.Fatalf("a job left running was not recovered and run: done=%q running=%q", ids(t, w, queue.Done), ids(t, w, queue.Running))
	}
}

func TestOneWorkerAtATime(t *testing.T) {
	w := newWorker(t)
	add(t, w, "j", "ok")
	held, err := lockfile.TryAcquire(LockPath(w.Out), "other worker", nil)
	if err != nil || held == nil {
		t.Fatal("test setup", err)
	}
	if err := w.Run(context.Background()); err != ErrBusy {
		t.Fatalf("got %v, want ErrBusy", err)
	}
	if ids(t, w, queue.Pending) != "j" {
		t.Fatal("a refused worker must not touch the queue")
	}
	held.Release()
	if err := w.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(LockPath(w.Out)); err == nil {
		t.Fatal("the worker lock must be released on exit")
	}
}

func TestStoppedWorkerPutsRunningJobBack(t *testing.T) {
	w := newWorker(t)
	w.Once = false
	add(t, w, "long", "sleep", "30000")
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- w.Run(ctx) }()
	deadline := time.Now().Add(10 * time.Second)
	for ids(t, w, queue.Running) != "long" {
		if time.Now().After(deadline) {
			t.Fatal("job never started")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("worker did not stop")
	}
	if ids(t, w, queue.Pending) != "long" || ids(t, w, queue.Failed) != "" {
		t.Fatalf("stopped job: pending=%q failed=%q", ids(t, w, queue.Pending), ids(t, w, queue.Failed))
	}
}

func TestIdleExit(t *testing.T) {
	w := newWorker(t)
	w.Once = false
	w.IdleExit = 60 * time.Millisecond
	start := time.Now()
	if err := w.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	if time.Since(start) < 60*time.Millisecond {
		t.Fatal("exited before the idle time")
	}
}

func TestStatusFile(t *testing.T) {
	w := newWorker(t)
	add(t, w, "s1", "ok")
	add(t, w, "s2", "fail", "3")
	if err := w.Run(context.Background()); err != nil {
		t.Fatal(err)
	}
	st, err := ReadStatus(w.Out)
	if err != nil {
		t.Fatal(err)
	}
	if st.Pending != 0 || len(st.Running) != 0 || st.Done != 1 || st.Failed != 1 || st.Updated.IsZero() {
		t.Fatalf("status %+v", st)
	}
	if p, ok := st.Slots["desktop/gotest"]; !ok || p.Limit != 3 || len(p.Holders) != 0 {
		t.Fatalf("slots in status: %+v", st.Slots)
	}
	if st.WorkerLive {
		t.Fatal("the worker has exited, so no live worker lock")
	}
	// a job that is running shows in a live status, taken straight from the folders
	add(t, w, "r1", "ok")
	w.Store.Move(queue.Pending, queue.Running, "r1")
	add(t, w, "p1", "ok")
	lock, _ := lockfile.TryAcquire(LockPath(w.Out), "worker", nil)
	defer lock.Release()
	live := BuildStatus(w.Out, w.Limits)
	if live.Pending != 1 || len(live.Running) != 1 || live.Running[0].ID != "r1" || !live.WorkerLive || live.WorkerPID != os.Getpid() {
		t.Fatalf("live status %+v", live)
	}
	b, _ := json.Marshal(live)
	if !strings.Contains(string(b), `"slots"`) {
		t.Fatal("slots missing from the JSON")
	}
}

func TestNoTempFilesLeftInQueue(t *testing.T) {
	w := newWorker(t)
	add(t, w, "t1", "ok")
	w.Run(context.Background())
	for _, st := range queue.States {
		ents, _ := os.ReadDir(w.Store.Dir(st))
		for _, e := range ents {
			if strings.HasPrefix(e.Name(), ".") {
				t.Fatalf("temp file %s left in %s", e.Name(), st)
			}
		}
	}
	ents, _ := os.ReadDir(w.Out)
	for _, e := range ents {
		if strings.HasPrefix(e.Name(), ".status-") {
			t.Fatalf("temp status file left: %s", e.Name())
		}
	}
}
