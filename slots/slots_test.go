package slots

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestLimitAndRelease(t *testing.T) {
	s := NewInProcess(map[string]map[string]int{"buildbox": {"heavy": 2}})
	var cur, max int32
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			rel, err := s.Acquire(context.Background(), "buildbox", "heavy")
			if err != nil {
				t.Error(err)
				return
			}
			n := atomic.AddInt32(&cur, 1)
			for {
				m := atomic.LoadInt32(&max)
				if n <= m || atomic.CompareAndSwapInt32(&max, m, n) {
					break
				}
			}
			time.Sleep(10 * time.Millisecond)
			atomic.AddInt32(&cur, -1)
			rel()
			rel() // idempotent
		}()
	}
	wg.Wait()
	if max != 2 {
		t.Fatalf("max concurrent %d, want 2", max)
	}
}

func TestUnconfiguredAndCancel(t *testing.T) {
	s := NewInProcess(map[string]map[string]int{"laptop": {"heavy": 1}})
	if _, err := s.Acquire(context.Background(), "laptop", "gotest"); err == nil {
		t.Fatal("unconfigured kind must error")
	}
	rel, _ := s.Acquire(context.Background(), "laptop", "heavy")
	defer rel()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if _, err := s.Acquire(ctx, "laptop", "heavy"); err == nil {
		t.Fatal("full pool with a dead context must error")
	}
}
