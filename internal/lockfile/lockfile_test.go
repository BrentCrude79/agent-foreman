package lockfile

import (
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

func writeLock(t *testing.T, path string, pid int, token string) {
	t.Helper()
	b := []byte(`{"pid":` + itoa(pid) + `,"started":"2026-01-01T00:00:00Z","label":"old","token":"` + token + `"}`)
	if err := os.WriteFile(path, b, 0o644); err != nil {
		t.Fatal(err)
	}
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	s := ""
	for ; n > 0; n /= 10 {
		s = string(rune('0'+n%10)) + s
	}
	return s
}

// withDead makes every pid but this process look dead.
func withDead(t *testing.T) {
	old := Alive
	Alive = func(pid int) bool { return pid == os.Getpid() }
	t.Cleanup(func() { Alive = old })
}

func TestSecondAcquireFailsWhileHeld(t *testing.T) {
	p := filepath.Join(t.TempDir(), "x.lock")
	h, err := TryAcquire(p, "a", nil)
	if err != nil || h == nil {
		t.Fatal(err)
	}
	h2, err := TryAcquire(p, "b", nil)
	if err != nil || h2 != nil {
		t.Fatalf("a held lock must not be taken: %v %v", h2, err)
	}
	h.Release()
	h.Release()
	if h3, _ := TryAcquire(p, "c", nil); h3 == nil {
		t.Fatal("a released lock must be free")
	}
}

func TestOnlyOneReclaimerWins(t *testing.T) {
	withDead(t)
	p := filepath.Join(t.TempDir(), "x.lock")
	writeLock(t, p, 999999, "dead")
	var wg sync.WaitGroup
	var mu sync.Mutex
	var winners []*Held
	for i := 0; i < 12; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			// a few rounds: the guard can make a contender wait one round
			for r := 0; r < 5; r++ {
				h, err := TryAcquire(p, "contender", nil)
				if err != nil {
					t.Error(err)
					return
				}
				if h != nil {
					mu.Lock()
					winners = append(winners, h)
					mu.Unlock()
					return
				}
				time.Sleep(time.Millisecond)
			}
		}()
	}
	wg.Wait()
	if len(winners) != 1 {
		t.Fatalf("%d goroutines hold one lock", len(winners))
	}
	if _, err := os.Stat(p + ".reclaim"); err == nil {
		t.Fatal("the reclaim guard was left behind")
	}
}

func TestFreshUnreadableLockIsNotStaleButOldOneIs(t *testing.T) {
	p := filepath.Join(t.TempDir(), "x.lock")
	os.WriteFile(p, nil, 0o644) // being created right now
	if _, stale, ok := Stale(p); !ok || stale {
		t.Fatalf("a fresh empty lock file is mid-creation: stale=%v ok=%v", stale, ok)
	}
	old := time.Now().Add(-time.Minute)
	os.Chtimes(p, old, old)
	if _, stale, ok := Stale(p); !ok || !stale {
		t.Fatalf("an old unreadable lock file is stale: stale=%v ok=%v", stale, ok)
	}
	if _, _, ok := Stale(p + ".none"); ok {
		t.Fatal("a missing file is not a lock")
	}
}

func TestLiveOwnerIsNeverReclaimed(t *testing.T) {
	p := filepath.Join(t.TempDir(), "x.lock")
	writeLock(t, p, os.Getpid(), "mine")
	var log []string
	h, err := TryAcquire(p, "x", func(f string, a ...any) { log = append(log, f) })
	if err != nil || h != nil || len(log) != 0 {
		t.Fatalf("live lock was taken: %v %v %v", h, err, log)
	}
}

func TestReleaseChecksToken(t *testing.T) {
	p := filepath.Join(t.TempDir(), "x.lock")
	h, _ := TryAcquire(p, "a", nil)
	writeLock(t, p, os.Getpid(), "another-token")
	h.Release()
	if _, err := os.Stat(p); err != nil {
		t.Fatal("release removed someone else's lock")
	}
}

// A lock whose pid now belongs to a process that started at another time is stale.
func TestReusedPidWithOtherStartTimeIsStale(t *testing.T) {
	oldS := Stamp
	t.Cleanup(func() { Stamp = oldS })
	p := filepath.Join(t.TempDir(), "x.lock")
	h, err := TryAcquire(p, "a", nil)
	if err != nil || h == nil {
		t.Fatal(err)
	}
	if h.Info.Stamp == 0 {
		t.Skip("no start time on this platform")
	}
	if _, stale, _ := Stale(p); stale {
		t.Fatal("own lock must not be stale")
	}
	Stamp = func(pid int) (int64, bool) { return h.Info.Stamp + 12345, true }
	if _, stale, ok := Stale(p); !ok || !stale {
		t.Fatal("a lock whose pid has another start time must be stale")
	}
	h2, _ := TryAcquire(p, "b", nil)
	if h2 == nil {
		t.Fatal("a reused-pid lock must be reclaimable")
	}
}

// A release that cannot delete the file says so.
func TestFailedReleaseIsLogged(t *testing.T) {
	p := filepath.Join(t.TempDir(), "x.lock")
	var logged []string
	h, err := TryAcquire(p, "a", func(f string, a ...any) { logged = append(logged, f) })
	if err != nil || h == nil {
		t.Fatal(err)
	}
	// An open handle blocks the delete on Windows; elsewhere the delete works.
	f, err := os.Open(p)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	h.Release()
	if _, serr := os.Stat(p); serr != nil {
		t.Skip("this platform deletes open files")
	}
	if len(logged) != 1 {
		t.Fatalf("failed release must be logged once, got %v", logged)
	}
}
