package worker

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"time"

	"foreman/internal/lockfile"
	"foreman/queue"
	"foreman/slots"
)

// RunningJob is a job in the running folder.
type RunningJob struct {
	ID      string     `json:"id"`
	Args    []string   `json:"args"`
	Started *time.Time `json:"started,omitempty"`
}

// Status is the content of <out>/status.json.
type Status struct {
	Updated    time.Time                  `json:"updated"`
	WorkerPID  int                        `json:"workerPid"`
	WorkerLive bool                       `json:"workerLive"`
	Pending    int                        `json:"pending"`
	Running    []RunningJob               `json:"running"`
	Done       int                        `json:"done"`
	Failed     int                        `json:"failed"`
	Slots      map[string]slots.PoolState `json:"slots"`
}

// StatusPath is the status file.
func StatusPath(out string) string { return filepath.Join(out, "status.json") }

// BuildStatus reads the queue and slot folders directly, so it is right
// whether or not a worker is running.
func BuildStatus(out string, limits map[string]map[string]int) Status {
	st := Status{Updated: time.Now().UTC(), Running: []RunningJob{}}
	store := &queue.Store{Root: filepath.Join(out, "queue")}
	if p, err := store.List(queue.Pending); err == nil {
		st.Pending = len(p)
	}
	if r, err := store.List(queue.Running); err == nil {
		for _, j := range r {
			st.Running = append(st.Running, RunningJob{ID: j.ID, Args: j.Args, Started: j.Started})
		}
	}
	if d, err := store.List(queue.Done); err == nil {
		st.Done = len(d)
	}
	if f, err := store.List(queue.Failed); err == nil {
		st.Failed = len(f)
	}
	if in, stale, ok := lockfile.Stale(LockPath(out)); ok {
		st.WorkerPID, st.WorkerLive = in.PID, !stale
	}
	st.Slots = slots.Snapshot(SlotsDir(out), limits)
	return st
}

func (w *Worker) writeStatus() {
	if err := WriteStatus(w.Out, BuildStatus(w.Out, w.Limits)); err != nil {
		w.logf("cannot write status.json: %v", err)
	}
}

// WriteStatus writes status.json atomically.
func WriteStatus(out string, st Status) error {
	b, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(out, 0o755); err != nil {
		return err
	}
	f, err := os.CreateTemp(out, ".status-*")
	if err != nil {
		return err
	}
	name := f.Name()
	if _, err := f.Write(append(b, '\n')); err != nil {
		f.Close()
		os.Remove(name)
		return err
	}
	if err := f.Close(); err != nil {
		os.Remove(name)
		return err
	}
	var rerr error
	for i := 0; i < 8; i++ {
		if rerr = os.Rename(name, StatusPath(out)); rerr == nil {
			return nil
		}
		time.Sleep(25 * time.Millisecond)
	}
	os.Remove(name)
	return rerr
}

// ReadStatus loads status.json; a missing file gives fs.ErrNotExist.
func ReadStatus(out string) (Status, error) {
	b, err := os.ReadFile(StatusPath(out))
	if err != nil {
		return Status{}, err
	}
	var st Status
	if err := json.Unmarshal(b, &st); err != nil {
		return Status{}, err
	}
	return st, nil
}

// IsNotExist reports a missing status file.
func IsNotExist(err error) bool { return errors.Is(err, fs.ErrNotExist) }
