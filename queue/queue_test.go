package queue

import (
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func store(t *testing.T) *Store { return &Store{Root: filepath.Join(t.TempDir(), "queue")} }

func TestAddWritesAtomicallyAndLeavesNoTemp(t *testing.T) {
	s := store(t)
	j, err := s.Add(Job{ID: "a1", Args: []string{"land", "run", "-label", "x", "abc"}, Note: "n"})
	if err != nil {
		t.Fatal(err)
	}
	got, err := s.Read(Pending, "a1")
	if err != nil || got.ID != j.ID || strings.Join(got.Args, " ") != "land run -label x abc" || got.Note != "n" || got.Enqueued.IsZero() {
		t.Fatalf("read back %+v %v", got, err)
	}
	ents, _ := os.ReadDir(s.Dir(Pending))
	if len(ents) != 1 || ents[0].Name() != "a1.json" {
		t.Fatalf("pending folder holds %v, want only a1.json", ents)
	}
}

func TestAddRefusesDuplicateIDInAnyFolder(t *testing.T) {
	s := store(t)
	if _, err := s.Add(Job{ID: "dup", Args: []string{"land"}}); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Add(Job{ID: "dup", Args: []string{"land"}}); err == nil {
		t.Fatal("duplicate in pending must be refused")
	}
	if err := s.Move(Pending, Done, "dup"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Add(Job{ID: "dup", Args: []string{"land"}}); err == nil {
		t.Fatal("duplicate in done must be refused")
	}
	if _, err := s.Add(Job{ID: "../evil", Args: []string{"land"}}); err == nil {
		t.Fatal("a path-like id must be refused")
	}
}

func TestConcurrentAddsSameIDOnlyOneWins(t *testing.T) {
	s := store(t)
	s.Init()
	var wg sync.WaitGroup
	var mu sync.Mutex
	ok := 0
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if _, err := s.Add(Job{ID: "race", Args: []string{"land"}}); err == nil {
				mu.Lock()
				ok++
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	if ok != 1 {
		t.Fatalf("%d adds of one id succeeded, want 1", ok)
	}
}

func TestValidateArgsRefusals(t *testing.T) {
	known := func(n string) bool { return n == "land" || n == "worker" || n == "queue" || n == "review" }
	for _, bad := range [][]string{nil, {}, {"worker", "run"}, {"queue", "add"}, {"review", "_exec", "-name", "x"}, {"nosuch"}, {"-config", "x"}} {
		if ValidateArgs(bad, known) == nil {
			t.Errorf("%v must be refused", bad)
		}
	}
	if err := ValidateArgs([]string{"land", "run"}, known); err != nil {
		t.Fatal(err)
	}
	if err := ValidateArgs([]string{"review", "status"}, known); err != nil {
		t.Fatal(err)
	}
}

func TestListOrderAndCancel(t *testing.T) {
	s := store(t)
	base := time.Date(2026, 11, 21, 10, 0, 0, 0, time.UTC)
	for _, c := range []struct {
		id string
		at time.Duration
	}{{"c", 2 * time.Minute}, {"a", 0}, {"b2", time.Minute}, {"b1", time.Minute}} {
		if _, err := s.Add(Job{ID: c.id, Args: []string{"land"}, Enqueued: base.Add(c.at)}); err != nil {
			t.Fatal(err)
		}
	}
	l, _ := s.List(Pending)
	var ids []string
	for _, j := range l {
		ids = append(ids, j.ID)
	}
	if strings.Join(ids, ",") != "a,b1,b2,c" {
		t.Fatalf("order %v", ids)
	}
	if err := s.Cancel("b1"); err != nil {
		t.Fatal(err)
	}
	if s.Find("b1") != "" {
		t.Fatal("cancelled job still exists")
	}
	if err := s.Move(Pending, Running, "a"); err != nil {
		t.Fatal(err)
	}
	if err := s.Cancel("a"); err == nil || !strings.Contains(err.Error(), "running") {
		t.Fatalf("a running job must not be cancelled: %v", err)
	}
	if err := s.Cancel("nope"); err == nil {
		t.Fatal("unknown id must error")
	}
}
