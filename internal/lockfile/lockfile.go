// Package lockfile implements the lock files foreman's slots and worker use:
// a file created with O_EXCL that holds {pid, started, label}. A lock whose
// process has ended is stale and is reclaimed. Standard library only; no
// listening port, no network.
package lockfile

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"time"

	"foreman/internal/pidlive"
)

// Info is the content of a lock file. Token lets release remove only its own
// file even if a stale lock was reclaimed under the same pid.
type Info struct {
	PID     int       `json:"pid"`
	Started time.Time `json:"started"`
	Label   string    `json:"label"`
	Token   string    `json:"token"`
	// Stamp is the holder process's start time (pidlive.Stamp), 0 when unknown;
	// it tells a live holder from a later process that reused its pid.
	Stamp int64 `json:"stamp,omitempty"`
}

// graceUnreadable is how long an empty or half-written lock file is still
// believed to be in the middle of its creation.
const graceUnreadable = 5 * time.Second

// guardStale is how old a reclaim guard must be before it is thrown away.
const guardStale = 30 * time.Second

// Alive is the process check; tests replace it.
var Alive = pidlive.Alive

// Stamp reads a process start time; tests replace it.
var Stamp = pidlive.Stamp

// ownerGone reports whether the process that wrote in is gone: not running, or
// its pid now belongs to a process that started at another time.
func ownerGone(in Info) bool {
	if !Alive(in.PID) {
		return true
	}
	if in.Stamp == 0 {
		return false
	}
	cur, ok := Stamp(in.PID)
	return ok && cur != in.Stamp
}

// Held is a lock this process owns.
type Held struct {
	Path string
	Info Info
	logf func(format string, a ...any)
}

// Read parses a lock file.
func Read(path string) (Info, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return Info{}, err
	}
	var in Info
	if err := json.Unmarshal(b, &in); err != nil {
		return Info{}, err
	}
	return in, nil
}

// Stale reports whether the lock at path belongs to a process that has ended.
// ok is false when the file is gone. An unreadable file counts as stale only
// once it is older than graceUnreadable.
func Stale(path string) (info Info, stale, ok bool) {
	b, rerr := os.ReadFile(path)
	if errors.Is(rerr, fs.ErrNotExist) {
		return Info{}, false, false
	}
	if rerr != nil {
		// Open in another process or being deleted: we cannot tell, so it is held.
		return Info{}, false, true
	}
	in, err := parse(b)
	if err != nil {
		st, serr := os.Stat(path)
		if serr != nil {
			return Info{}, false, false
		}
		return Info{}, time.Since(st.ModTime()) > graceUnreadable, true
	}
	return in, ownerGone(in), true
}

func newToken() string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// TryAcquire makes one attempt to take the lock at path. It returns held ==
// nil with no error when a live process holds it. A stale lock is reclaimed
// and logf (may be nil) says so. The parent folder is created if missing.
func TryAcquire(path, label string, logf func(format string, a ...any)) (*Held, error) {
	h, err := tryAcquire(path, label, logf)
	if h != nil {
		h.logf = logf
	}
	return h, err
}

func tryAcquire(path, label string, logf func(format string, a ...any)) (*Held, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	if h, err := create(path, label); h != nil || (err != nil && !busy(err)) {
		return h, err
	}
	// Another process holds the lock. Is that process (its owner) gone?
	prev, stale, ok := Stale(path)
	if !ok {
		return nil, nil // vanished meanwhile: the caller polls again at once
	}
	if !stale {
		return nil, nil
	}
	// Reclaim under a guard so two reclaimers cannot remove each other's new lock.
	guard := path + ".reclaim"
	g, err := os.OpenFile(guard, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		if busy(err) {
			if st, serr := os.Stat(guard); serr == nil && time.Since(st.ModTime()) > guardStale {
				_ = os.Remove(guard)
			}
			return nil, nil
		}
		return nil, err
	}
	g.Close()
	defer os.Remove(guard)
	// Re-check under the guard: still the same stale lock?
	cur, stale2, ok2 := Stale(path)
	if !ok2 || !stale2 || cur.Token != prev.Token || cur.PID != prev.PID {
		return nil, nil
	}
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		if busy(err) {
			return nil, nil
		}
		return nil, err
	}
	if logf != nil {
		logf("reclaimed stale lock %s (pid %d gone, label %q, started %s)", path, prev.PID, prev.Label, prev.Started.Format(time.RFC3339))
	}
	h, err := create(path, label)
	if busy(err) {
		return nil, nil // someone else took the freed slot first
	}
	return h, err
}

func create(path, label string) (*Held, error) {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return nil, err
	}
	in := Info{PID: os.Getpid(), Started: time.Now().UTC(), Label: label, Token: newToken()}
	if st, ok := Stamp(in.PID); ok {
		in.Stamp = st
	}
	b, _ := json.Marshal(in)
	if _, err := f.Write(b); err != nil {
		f.Close()
		os.Remove(path)
		return nil, err
	}
	if err := f.Close(); err != nil {
		os.Remove(path)
		return nil, err
	}
	return &Held{Path: path, Info: in}, nil
}

// Release removes the lock file only if it is still this holder's own.
// Calling it twice is safe.
func (h *Held) Release() {
	if h == nil {
		return
	}
	cur, err := Read(h.Path)
	if err != nil || cur.Token != h.Info.Token || cur.PID != h.Info.PID {
		return
	}
	// A poller reading the file can make the delete fail for a moment on Windows.
	var last error
	for i := 0; i < 20; i++ {
		err := os.Remove(h.Path)
		if err == nil || errors.Is(err, fs.ErrNotExist) {
			return
		}
		last = err
		time.Sleep(25 * time.Millisecond)
	}
	// The lock stays, held by a live process: say so, or the next job waits for no visible reason.
	if h.logf != nil {
		h.logf("could not release lock %s after 20 tries: %v", h.Path, last)
	}
}

// String is for log lines.
func (i Info) String() string {
	return fmt.Sprintf("pid %d label %q since %s", i.PID, i.Label, i.Started.Format(time.RFC3339))
}

// busy reports an error that only means somebody else has the file right now:
// it exists, or (on Windows) it is open in another process or being deleted.
// The caller treats it as "held" and tries again at its next poll.
func busy(err error) bool {
	return errors.Is(err, fs.ErrExist) || errors.Is(err, fs.ErrPermission) || sharing(err)
}

func parse(b []byte) (Info, error) {
	var in Info
	if err := json.Unmarshal(b, &in); err != nil {
		return Info{}, err
	}
	return in, nil
}
