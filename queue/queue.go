// Package queue is foreman's job queue: one JSON file per job in
// <root>/{pending,running,done,failed}/, moved between folders by rename.
// Every write is atomic (temp file, then rename or link).
package queue

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

// Folder names.
const (
	Pending = "pending"
	Running = "running"
	Done    = "done"
	Failed  = "failed"
)

// States lists the folders in life-cycle order.
var States = []string{Pending, Running, Done, Failed}

// Job is one queue file.
type Job struct {
	ID       string    `json:"id"`
	Args     []string  `json:"args"`
	Enqueued time.Time `json:"enqueued"`
	Note     string    `json:"note,omitempty"`
	// Set by the worker.
	Started   *time.Time `json:"started,omitempty"`
	Finished  *time.Time `json:"finished,omitempty"`
	WorkerPID int        `json:"workerPid,omitempty"`
	ExitCode  *int       `json:"exitCode,omitempty"`
	Error     string     `json:"error,omitempty"`
}

// Store is a queue rooted at Root (<out>/queue).
type Store struct{ Root string }

var idRE = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$`)

// ForbiddenCommands cannot be queued: a job must not manage the queue or start workers.
var ForbiddenCommands = map[string]bool{"worker": true, "queue": true}

// ValidateArgs checks the argv of a job. known reports whether a name is one
// of foreman's own subcommands (nil skips that check).
func ValidateArgs(args []string, known func(string) bool) error {
	if len(args) == 0 {
		return errors.New("a job needs foreman arguments after --")
	}
	if strings.HasPrefix(args[0], "-") {
		return fmt.Errorf("a job starts with a foreman subcommand, not %q", args[0])
	}
	if ForbiddenCommands[args[0]] {
		return fmt.Errorf("the %q subcommand cannot be queued", args[0])
	}
	// `review _exec` is the internal background process of one reviewer; it is
	// started only by `review run`, never by hand or from the queue.
	if args[0] == "review" && len(args) > 1 && args[1] == "_exec" {
		return errors.New("review _exec is internal and cannot be queued")
	}
	if known != nil && !known(args[0]) {
		return fmt.Errorf("%q is not a foreman subcommand", args[0])
	}
	return nil
}

// Dir returns the folder of a state.
func (s *Store) Dir(state string) string { return filepath.Join(s.Root, state) }

// LogPath is where a job's output goes.
func (s *Store) LogPath(id string) string { return filepath.Join(s.Root, "logs", id+".log") }

// Path is a job file in a state.
func (s *Store) Path(state, id string) string { return filepath.Join(s.Dir(state), id+".json") }

// Init creates the folders.
func (s *Store) Init() error {
	for _, d := range append([]string{"logs"}, States...) {
		if err := os.MkdirAll(filepath.Join(s.Root, d), 0o755); err != nil {
			return err
		}
	}
	return nil
}

// NewID returns a sortable unique id.
func NewID(now time.Time) string {
	var b [3]byte
	_, _ = rand.Read(b[:])
	return now.UTC().Format("20060102-150405") + "-" + hex.EncodeToString(b[:])
}

// Find returns the state a job id is in, or "".
func (s *Store) Find(id string) string {
	for _, st := range States {
		if _, err := os.Stat(s.Path(st, id)); err == nil {
			return st
		}
	}
	return ""
}

// Add writes a new pending job. A job whose id is already in any folder is refused.
func (s *Store) Add(j Job) (Job, error) {
	if err := s.Init(); err != nil {
		return j, err
	}
	if j.Enqueued.IsZero() {
		j.Enqueued = time.Now().UTC()
	}
	if j.ID == "" {
		j.ID = NewID(j.Enqueued)
	}
	if !idRE.MatchString(j.ID) {
		return j, fmt.Errorf("queue: job id %q must match %s", j.ID, idRE)
	}
	if st := s.Find(j.ID); st != "" {
		return j, fmt.Errorf("queue: job id %q already exists (%s)", j.ID, st)
	}
	return j, s.writeNew(Pending, j)
}

// writeNew writes the file under a temp name, then links it into place so an
// existing file is never overwritten; the temp file is then removed.
func (s *Store) writeNew(state string, j Job) error {
	tmp, err := s.writeTemp(state, j)
	if err != nil {
		return err
	}
	defer os.Remove(tmp)
	final := s.Path(state, j.ID)
	if err := os.Link(tmp, final); err != nil {
		if errors.Is(err, fs.ErrExist) {
			return fmt.Errorf("queue: job id %q already exists", j.ID)
		}
		// A file system without hard links: fall back to a checked rename.
		if _, serr := os.Stat(final); serr == nil {
			return fmt.Errorf("queue: job id %q already exists", j.ID)
		}
		return os.Rename(tmp, final)
	}
	return nil
}

func (s *Store) writeTemp(state string, j Job) (string, error) {
	b, err := json.MarshalIndent(j, "", "  ")
	if err != nil {
		return "", err
	}
	f, err := os.CreateTemp(s.Dir(state), ".tmp-*")
	if err != nil {
		return "", err
	}
	name := f.Name()
	if _, err := f.Write(append(b, '\n')); err != nil {
		f.Close()
		os.Remove(name)
		return "", err
	}
	if err := f.Close(); err != nil {
		os.Remove(name)
		return "", err
	}
	return name, nil
}

// Rewrite atomically replaces an existing job file in a state.
func (s *Store) Rewrite(state string, j Job) error {
	tmp, err := s.writeTemp(state, j)
	if err != nil {
		return err
	}
	if err := renameRetry(tmp, s.Path(state, j.ID)); err != nil {
		os.Remove(tmp)
		return err
	}
	return nil
}

// Read loads one job.
func (s *Store) Read(state, id string) (Job, error) {
	b, err := os.ReadFile(s.Path(state, id))
	if err != nil {
		return Job{}, err
	}
	var j Job
	if err := json.Unmarshal(b, &j); err != nil {
		return Job{}, fmt.Errorf("queue: %s: %w", s.Path(state, id), err)
	}
	return j, nil
}

// List returns the jobs of one state, oldest first (enqueued, then id).
// Unreadable files are skipped.
func (s *Store) List(state string) ([]Job, error) {
	ents, err := os.ReadDir(s.Dir(state))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []Job
	for _, e := range ents {
		n := e.Name()
		if e.IsDir() || !strings.HasSuffix(n, ".json") || strings.HasPrefix(n, ".") {
			continue
		}
		j, err := s.Read(state, strings.TrimSuffix(n, ".json"))
		if err != nil {
			continue
		}
		out = append(out, j)
	}
	sort.Slice(out, func(a, b int) bool {
		if !out[a].Enqueued.Equal(out[b].Enqueued) {
			return out[a].Enqueued.Before(out[b].Enqueued)
		}
		return out[a].ID < out[b].ID
	})
	return out, nil
}

// Move renames a job file between states. It fails if the source is gone
// (another process took it).
func (s *Store) Move(from, to, id string) error {
	return renameRetry(s.Path(from, id), s.Path(to, id))
}

// Cancel removes a pending job. A job that is running, finished or unknown is refused.
func (s *Store) Cancel(id string) error {
	if !idRE.MatchString(id) {
		return fmt.Errorf("queue: bad job id %q", id)
	}
	err := os.Remove(s.Path(Pending, id))
	if err == nil {
		return nil
	}
	if st := s.Find(id); st != "" {
		return fmt.Errorf("queue: job %s is %s, only pending jobs can be cancelled", id, st)
	}
	return fmt.Errorf("queue: no job %q", id)
}

// renameRetry renames, retrying briefly: on Windows a rename over or of a file
// another process has open for reading fails with a sharing violation.
func renameRetry(from, to string) error {
	var err error
	for i := 0; i < 8; i++ {
		if err = os.Rename(from, to); err == nil || errors.Is(err, fs.ErrNotExist) {
			return err
		}
		time.Sleep(25 * time.Millisecond)
	}
	return err
}
