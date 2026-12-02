// Package slots limits how many jobs run on each host at once. Step 2
// replaces the in-process implementation with lock files shared by every
// process; callers always take a slot through the Slots interface and never
// run a job on a host by themselves.
package slots

import (
	"context"
	"fmt"
	"foreman/internal/lockfile"
	"io"
	"path/filepath"
	"strconv"
	"sync"
	"time"
)

// Slots hands out per-host, per-kind concurrency slots.
type Slots interface {
	// Acquire blocks until a slot of that kind is free on host or ctx ends.
	// The returned release function frees the slot; calling it twice is safe.
	Acquire(ctx context.Context, host, kind string) (release func(), err error)
}

// InProcess limits jobs inside one process only.
type InProcess struct {
	pools map[string]chan struct{}
}

// NewInProcess builds a pool for every host and kind in limits.
func NewInProcess(limits map[string]map[string]int) *InProcess {
	p := &InProcess{pools: map[string]chan struct{}{}}
	for h, kinds := range limits {
		for k, n := range kinds {
			if n > 0 {
				p.pools[h+"\x00"+k] = make(chan struct{}, n)
			}
		}
	}
	return p
}

// Acquire implements Slots.
func (p *InProcess) Acquire(ctx context.Context, host, kind string) (func(), error) {
	ch, ok := p.pools[host+"\x00"+kind]
	if !ok {
		return nil, fmt.Errorf("slots: no %q slots configured on host %q", kind, host)
	}
	select {
	case ch <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	var once sync.Once
	return func() { once.Do(func() { <-ch }) }, nil
}

// File limits jobs across every foreman process on this machine with lock
// files: <Dir>/<host>-<kind>/slot-<i>.lock, created with O_EXCL and holding
// {pid, started, label}. A lock whose process has ended is reclaimed.
type File struct {
	Dir    string
	Limits map[string]map[string]int
	// Label is written into every lock this value takes.
	Label string
	// Poll is how often a waiting Acquire looks again (default 2 s, never more).
	Poll time.Duration
	// Log, if set, hears about reclaimed stale locks.
	Log io.Writer
}

// NewFile builds a lock-file slot pool under dir.
func NewFile(dir string, limits map[string]map[string]int, label string, log io.Writer) *File {
	return &File{Dir: dir, Limits: limits, Label: label, Poll: 2 * time.Second, Log: log}
}

// PoolDir is the folder of one host and kind.
func PoolDir(dir, host, kind string) string { return filepath.Join(dir, host+"-"+kind) }

func slotPath(dir string, i int) string { return filepath.Join(dir, "slot-"+strconv.Itoa(i)+".lock") }

// Acquire implements Slots. It polls until a slot is free or ctx ends.
func (f *File) Acquire(ctx context.Context, host, kind string) (func(), error) {
	n := f.Limits[host][kind]
	if n < 1 {
		return nil, fmt.Errorf("slots: no %q slots configured on host %q", kind, host)
	}
	poll := f.Poll
	if poll <= 0 || poll > 2*time.Second {
		poll = 2 * time.Second
	}
	dir := PoolDir(f.Dir, host, kind)
	logf := func(format string, a ...any) {
		if f.Log != nil {
			fmt.Fprintf(f.Log, "slots: "+format+"\n", a...)
		}
	}
	for {
		for i := 0; i < n; i++ {
			h, err := lockfile.TryAcquire(slotPath(dir, i), f.Label, logf)
			if err != nil {
				return nil, fmt.Errorf("slots: %s/%s: %w", host, kind, err)
			}
			if h != nil {
				var once sync.Once
				return func() { once.Do(h.Release) }, nil
			}
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(poll):
		}
	}
}

// Holder is one slot lock as found on disk.
type Holder struct {
	Slot    int       `json:"slot"`
	PID     int       `json:"pid"`
	Started time.Time `json:"started"`
	Label   string    `json:"label"`
	Stale   bool      `json:"stale"`
}

// PoolState is one host/kind pool: its limit and who holds it.
type PoolState struct {
	Limit   int      `json:"limit"`
	Holders []Holder `json:"holders"`
}

// Snapshot reads the slot folders directly (no process needs to be running)
// and returns "host/kind" -> state for every configured pool.
func Snapshot(dir string, limits map[string]map[string]int) map[string]PoolState {
	out := map[string]PoolState{}
	for host, kinds := range limits {
		for kind, n := range kinds {
			st := PoolState{Limit: n, Holders: []Holder{}}
			pd := PoolDir(dir, host, kind)
			for i := 0; i < n; i++ {
				info, stale, ok := lockfile.Stale(slotPath(pd, i))
				if !ok {
					continue
				}
				st.Holders = append(st.Holders, Holder{Slot: i, PID: info.PID, Started: info.Started, Label: info.Label, Stale: stale})
			}
			out[host+"/"+kind] = st
		}
	}
	return out
}
