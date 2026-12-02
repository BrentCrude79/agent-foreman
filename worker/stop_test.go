package worker

import (
	"context"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"foreman/queue"
)

// fakeStop is the child of the stop tests: "softstop DIR" announces itself,
// waits for the interrupt and writes a marker before leaving; "deaf DIR" ignores
// the interrupt.
func fakeStop(mode, dir string) int {
	c := make(chan os.Signal, 1)
	signal.Notify(c, os.Interrupt)
	os.WriteFile(filepath.Join(dir, "ready"), nil, 0o644)
	if mode == "deaf" {
		time.Sleep(time.Minute)
		return 0
	}
	select {
	case <-c:
		os.WriteFile(filepath.Join(dir, "cleaned"), nil, 0o644)
		return 0
	case <-time.After(time.Minute):
		return 3
	}
}

func startStopJob(t *testing.T, w *Worker, id, mode, dir string) (cancel func(), done chan error) {
	t.Helper()
	w.Once = false
	add(t, w, id, mode, dir)
	ctx, c := context.WithCancel(context.Background())
	done = make(chan error, 1)
	go func() { done <- w.Run(ctx) }()
	for i := 0; i < 1000; i++ {
		if _, err := os.Stat(filepath.Join(dir, "ready")); err == nil {
			return c, done
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("job never started")
	return
}

// A stopped job's child gets a soft stop first and may clean up before it ends.
func TestStopIsSoftFirst(t *testing.T) {
	w := newWorker(t)
	w.StopGrace = 20 * time.Second
	dir := t.TempDir()
	cancel, done := startStopJob(t, w, "soft", "softstop", dir)
	start := time.Now()
	cancel()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("worker did not stop")
	}
	if _, err := os.Stat(filepath.Join(dir, "cleaned")); err != nil {
		t.Fatalf("the child never got the soft stop (killed after %s): %v", time.Since(start), err)
	}
}

// A child that ignores the soft stop is killed after the grace period, not before.
func TestStopKillsAfterGrace(t *testing.T) {
	w := newWorker(t)
	w.StopGrace = 1500 * time.Millisecond
	var log strings.Builder
	w.Log = &log
	dir := t.TempDir()
	cancel, done := startStopJob(t, w, "deaf", "deaf", dir)
	start := time.Now()
	cancel()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("worker did not stop")
	}
	if d := time.Since(start); d < time.Second {
		t.Fatalf("killed after only %s, before the grace period", d)
	}
	if ids(t, w, queue.Pending) != "deaf" {
		t.Fatalf("pending = %q", ids(t, w, queue.Pending))
	}
	if !strings.Contains(log.String(), "killed") {
		t.Fatalf("no kill logged: %s", log.String())
	}
}

// A job whose result was recorded before the worker died is moved, not rerun.
func TestRecoverMovesAJobWithARecordedResult(t *testing.T) {
	w := newWorker(t)
	for _, c := range []struct {
		id   string
		code int
		want string
	}{{"fin-ok", 0, queue.Done}, {"fin-bad", 2, queue.Failed}} {
		add(t, w, c.id, "ok")
		if err := w.Store.Move(queue.Pending, queue.Running, c.id); err != nil {
			t.Fatal(err)
		}
		j, _ := w.Store.Read(queue.Running, c.id)
		now, code := time.Now().UTC(), c.code
		j.Finished, j.ExitCode = &now, &code
		if err := w.Store.Rewrite(queue.Running, j); err != nil {
			t.Fatal(err)
		}
	}
	if err := w.recover(); err != nil {
		t.Fatal(err)
	}
	if ids(t, w, queue.Done) != "fin-ok" || ids(t, w, queue.Failed) != "fin-bad" || ids(t, w, queue.Pending) != "" || ids(t, w, queue.Running) != "" {
		t.Fatalf("done=%q failed=%q pending=%q running=%q", ids(t, w, queue.Done), ids(t, w, queue.Failed), ids(t, w, queue.Pending), ids(t, w, queue.Running))
	}
}
