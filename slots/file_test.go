package slots

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"foreman/internal/lockfile"
)

var lim = map[string]map[string]int{"local1": {"gotest": 3}, "runner_a": {"heavy": 2}, "runner_b": {"heavy": 1}, "reviewer1": {"review": 1}}

func newPool(t *testing.T) *File {
	f := NewFile(t.TempDir(), lim, "test", nil)
	f.Poll = 5 * time.Millisecond
	return f
}

// TestMain doubles as the helper process of TestLimitAcrossProcesses.
func TestMain(m *testing.M) {
	if dir := os.Getenv("FOREMAN_SLOT_HELPER"); dir != "" {
		os.Exit(helper(dir))
	}
	os.Exit(m.Run())
}

func helper(dir string) int {
	f := NewFile(filepath.Join(dir, "slots"), lim, "helper", nil)
	f.Poll = 5 * time.Millisecond
	cnt := filepath.Join(dir, "cnt")
	mine := filepath.Join(cnt, strconv.Itoa(os.Getpid()))
	for i := 0; i < 6; i++ {
		rel, err := f.Acquire(context.Background(), "runner_a", "heavy")
		if err != nil {
			return 3
		}
		if err := os.WriteFile(mine, nil, 0o644); err != nil {
			return 4
		}
		ents, _ := os.ReadDir(cnt)
		if len(ents) > 2 {
			_ = os.WriteFile(filepath.Join(dir, "VIOLATION"), []byte(strconv.Itoa(len(ents))), 0o644)
		}
		if len(ents) == 2 {
			_ = os.WriteFile(filepath.Join(dir, "SAW2-"+strconv.Itoa(os.Getpid())), nil, 0o644)
		}
		time.Sleep(40 * time.Millisecond)
		os.Remove(mine)
		rel()
	}
	return 0
}

func TestLimitAcrossProcesses(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "cnt"), 0o755); err != nil {
		t.Fatal(err)
	}
	var cmds []*exec.Cmd
	for i := 0; i < 4; i++ {
		c := exec.Command(os.Args[0], "-test.run=NONE")
		c.Env = append(os.Environ(), "FOREMAN_SLOT_HELPER="+dir)
		var out bytes.Buffer
		c.Stdout, c.Stderr = &out, &out
		if err := c.Start(); err != nil {
			t.Fatal(err)
		}
		cmds = append(cmds, c)
	}
	for _, c := range cmds {
		if err := c.Wait(); err != nil {
			t.Fatalf("helper failed: %v", err)
		}
	}
	if b, err := os.ReadFile(filepath.Join(dir, "VIOLATION")); err == nil {
		t.Fatalf("limit 2 exceeded: %s holders at once", b)
	}
	saw := 0
	ents, _ := os.ReadDir(dir)
	for _, e := range ents {
		if strings.HasPrefix(e.Name(), "SAW2-") {
			saw++
		}
	}
	if saw == 0 {
		t.Fatal("two processes never held slots together: the test proves nothing")
	}
}

func TestLimitInProcessFiles(t *testing.T) {
	f := newPool(t)
	var rels []func()
	for i := 0; i < 3; i++ {
		r, err := f.Acquire(context.Background(), "local1", "gotest")
		if err != nil {
			t.Fatal(err)
		}
		rels = append(rels, r)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Millisecond)
	defer cancel()
	if _, err := f.Acquire(ctx, "local1", "gotest"); err == nil {
		t.Fatal("a fourth gotest slot must not be granted")
	}
	rels[1]()
	r, err := f.Acquire(context.Background(), "local1", "gotest")
	if err != nil {
		t.Fatal(err)
	}
	r()
	rels[0]()
	rels[2]()
}

func TestUnconfiguredKind(t *testing.T) {
	f := newPool(t)
	if _, err := f.Acquire(context.Background(), "runner_b", "gotest"); err == nil {
		t.Fatal("unconfigured kind must error")
	}
}

func TestCancelWhileWaiting(t *testing.T) {
	f := newPool(t)
	rel, _ := f.Acquire(context.Background(), "runner_b", "heavy")
	defer rel()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { _, err := f.Acquire(ctx, "runner_b", "heavy"); done <- err }()
	time.Sleep(30 * time.Millisecond)
	cancel()
	select {
	case err := <-done:
		if err != context.Canceled {
			t.Fatalf("got %v, want context.Canceled", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Acquire did not return after cancel")
	}
}

func TestStaleLockIsReclaimed(t *testing.T) {
	var log bytes.Buffer
	f := newPool(t)
	f.Log = &log
	pd := PoolDir(f.Dir, "reviewer1", "review")
	if err := os.MkdirAll(pd, 0o755); err != nil {
		t.Fatal(err)
	}
	// A lock of a process that has certainly ended.
	c := exec.Command(os.Args[0], "-test.run=NONE")
	if err := c.Run(); err != nil {
		t.Fatal(err)
	}
	dead := `{"pid":` + strconv.Itoa(c.Process.Pid) + `,"started":"2026-01-01T00:00:00Z","label":"ghost","token":"x"}`
	if err := os.WriteFile(filepath.Join(pd, "slot-0.lock"), []byte(dead), 0o644); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	rel, err := f.Acquire(ctx, "reviewer1", "review")
	if err != nil {
		t.Fatalf("a stale lock must be reclaimed: %v", err)
	}
	defer rel()
	if !strings.Contains(log.String(), "reclaimed stale lock") || !strings.Contains(log.String(), "ghost") {
		t.Fatalf("reclaim not logged: %q", log.String())
	}
	in, err := lockfile.Read(filepath.Join(pd, "slot-0.lock"))
	if err != nil || in.PID != os.Getpid() {
		t.Fatalf("new lock should be ours: %+v %v", in, err)
	}
}

func TestLiveLockIsNotReclaimed(t *testing.T) {
	f := newPool(t)
	// A lock of a live process (this one), written by hand with another label.
	pd := PoolDir(f.Dir, "reviewer1", "review")
	os.MkdirAll(pd, 0o755)
	live := `{"pid":` + strconv.Itoa(os.Getpid()) + `,"started":"2026-01-01T00:00:00Z","label":"alive","token":"y"}`
	os.WriteFile(filepath.Join(pd, "slot-0.lock"), []byte(live), 0o644)
	ctx, cancel := context.WithTimeout(context.Background(), 80*time.Millisecond)
	defer cancel()
	if _, err := f.Acquire(ctx, "reviewer1", "review"); err == nil {
		t.Fatal("a live lock must never be reclaimed")
	}
}

func TestReleaseRemovesOnlyOwnFile(t *testing.T) {
	f := newPool(t)
	rel, err := f.Acquire(context.Background(), "reviewer1", "review")
	if err != nil {
		t.Fatal(err)
	}
	path := slotPath(PoolDir(f.Dir, "reviewer1", "review"), 0)
	// Someone else's lock now sits where ours was (ours was reclaimed).
	other := `{"pid":` + strconv.Itoa(os.Getpid()) + `,"started":"2026-01-01T00:00:00Z","label":"other","token":"someone-else"}`
	if err := os.WriteFile(path, []byte(other), 0o644); err != nil {
		t.Fatal(err)
	}
	rel()
	if _, err := os.Stat(path); err != nil {
		t.Fatal("release removed a file that is not its own")
	}
	os.Remove(path)
	rel2, _ := f.Acquire(context.Background(), "reviewer1", "review")
	rel2()
	rel2() // idempotent
	if _, err := os.Stat(path); err == nil {
		t.Fatal("release must remove its own file")
	}
}

func TestSnapshot(t *testing.T) {
	f := newPool(t)
	rel, _ := f.Acquire(context.Background(), "local1", "gotest")
	defer rel()
	s := Snapshot(f.Dir, lim)
	st := s["local1/gotest"]
	if st.Limit != 3 || len(st.Holders) != 1 || st.Holders[0].Slot != 0 || st.Holders[0].PID != os.Getpid() || st.Holders[0].Label != "test" || st.Holders[0].Stale {
		t.Fatalf("snapshot wrong: %+v", st)
	}
	if len(s["runner_a/heavy"].Holders) != 0 {
		t.Fatal("runner_a should be empty")
	}
}
