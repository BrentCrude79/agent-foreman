// Package worker runs queued foreman jobs without listening on any port: it
// polls the queue folders, runs each job as a child process of the same
// executable, and keeps <out>/status.json current. One worker runs at a time
// (<out>/worker.lock); the machine slots limit what the jobs may do.
package worker

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"time"

	"foreman/internal/lockfile"
	"foreman/queue"
)

// ErrBusy means another worker is already running.
var ErrBusy = errors.New("worker: another worker is already running")

// Worker is one worker's settings.
type Worker struct {
	// Out is foreman's output folder; the queue is <Out>/queue.
	Out   string
	Store *queue.Store
	// Limits are the slot limits, for the status file.
	Limits map[string]map[string]int
	// Max is how many jobs may run at once (default 2).
	Max int
	// Once drains what is pending and exits.
	Once bool
	// Poll is how often the queue is looked at (default 30 s).
	Poll time.Duration
	// IdleExit ends a worker with nothing to do for this long (default 15 min).
	IdleExit time.Duration
	// Command builds the child process for a job's argv. The default runs this
	// same executable with the argv; tests replace it with a fake.
	Command func(args []string) (*exec.Cmd, error)
	// Log receives one line per event.
	Log io.Writer
	// StopGrace is how long a stopped job's child may take to finish after the
	// soft stop (CTRL_BREAK) before it is killed (default 60 s).
	StopGrace time.Duration

	logMu sync.Mutex
}

// New returns a worker for the queue under out with defaults filled in.
func New(out string, limits map[string]map[string]int, log io.Writer) *Worker {
	return &Worker{Out: out, Store: &queue.Store{Root: filepath.Join(out, "queue")}, Limits: limits, Max: 2,
		Poll: 30 * time.Second, IdleExit: 15 * time.Minute, Command: SelfCommand, Log: log}
}

// SelfCommand runs this executable with args.
func SelfCommand(args []string) (*exec.Cmd, error) {
	exe, err := os.Executable()
	if err != nil {
		return nil, err
	}
	return exec.Command(exe, args...), nil
}

// LockPath is the one-worker lock.
func LockPath(out string) string { return filepath.Join(out, "worker.lock") }

// SlotsDir is where the slot locks live.
func SlotsDir(out string) string { return filepath.Join(out, "slots") }

func (w *Worker) logf(format string, a ...any) {
	if w.Log == nil {
		return
	}
	w.logMu.Lock()
	defer w.logMu.Unlock()
	fmt.Fprintf(w.Log, "%s worker: %s\n", time.Now().Format("15:04:05"), fmt.Sprintf(format, a...))
}

type result struct {
	id          string
	interrupted bool
}

// Run works the queue until it is drained (Once), idle for IdleExit, or ctx ends.
func (w *Worker) Run(ctx context.Context) error {
	if w.Max < 1 {
		w.Max = 2
	}
	if w.Poll <= 0 {
		w.Poll = 30 * time.Second
	}
	if w.Command == nil {
		w.Command = SelfCommand
	}
	if err := w.Store.Init(); err != nil {
		return err
	}
	lock, err := lockfile.TryAcquire(LockPath(w.Out), "worker", w.logf)
	if err != nil {
		return err
	}
	if lock == nil {
		return ErrBusy
	}
	defer w.writeStatus() // runs after the lock is released
	defer lock.Release()
	if err := w.recover(); err != nil {
		return err
	}

	results := make(chan result)
	active := map[string]bool{}
	idleSince := time.Now()
	var wg sync.WaitGroup
	defer wg.Wait()

	for {
		for ctx.Err() == nil && len(active) < w.Max {
			j, ok := w.claim()
			if !ok {
				break
			}
			active[j.ID] = true
			wg.Add(1)
			go func() { defer wg.Done(); results <- w.runJob(ctx, j) }()
		}
		w.writeStatus()
		if ctx.Err() != nil {
			// Wait for the killed children to be put back, then leave.
			for len(active) > 0 {
				r := <-results
				delete(active, r.id)
			}
			return ctx.Err()
		}
		pending, _ := w.Store.List(queue.Pending)
		if len(active) == 0 && len(pending) == 0 {
			if w.Once {
				return nil
			}
			if w.IdleExit > 0 && time.Since(idleSince) >= w.IdleExit {
				w.logf("idle for %s, exiting", w.IdleExit)
				return nil
			}
		} else if len(active) > 0 || len(pending) > 0 {
			idleSince = time.Now()
		}
		select {
		case r := <-results:
			delete(active, r.id)
			idleSince = time.Now()
		case <-time.After(w.Poll):
		case <-ctx.Done():
		}
	}
}

// recover moves every job left in running by a dead worker back to pending.
// It runs only while this worker holds the lock, so no live worker owns them.
func (w *Worker) recover() error {
	jobs, err := w.Store.List(queue.Running)
	if err != nil {
		return err
	}
	for _, j := range jobs {
		if j.Finished != nil && j.ExitCode != nil {
			// The result was recorded before the worker died: move it, never rerun.
			state := queue.Done
			if *j.ExitCode != 0 {
				state = queue.Failed
			}
			if err := w.Store.Move(queue.Running, state, j.ID); err != nil {
				return err
			}
			w.logf("job %s had its result recorded (exit %d) before the worker died: moved to %s, not rerun", j.ID, *j.ExitCode, state)
			continue
		}
		if err := w.putBack(j); err != nil {
			return err
		}
		w.logf("job %s was left running by a dead worker: back to pending", j.ID)
	}
	return nil
}

func (w *Worker) putBack(j queue.Job) error {
	j.Started, j.WorkerPID = nil, 0
	if err := w.Store.Rewrite(queue.Running, j); err != nil {
		return err
	}
	return w.Store.Move(queue.Running, queue.Pending, j.ID)
}

// claim takes the oldest pending job into running.
func (w *Worker) claim() (queue.Job, bool) {
	jobs, _ := w.Store.List(queue.Pending)
	for _, j := range jobs {
		if err := w.Store.Move(queue.Pending, queue.Running, j.ID); err != nil {
			continue // cancelled meanwhile
		}
		now := time.Now().UTC()
		j.Started, j.WorkerPID = &now, os.Getpid()
		if err := w.Store.Rewrite(queue.Running, j); err != nil {
			w.logf("job %s: cannot record start: %v", j.ID, err)
		}
		w.logf("job %s started: foreman %v", j.ID, j.Args)
		return j, true
	}
	return queue.Job{}, false
}

func (w *Worker) runJob(ctx context.Context, j queue.Job) result {
	code, runErr := w.exec(ctx, j)
	if ctx.Err() != nil && (runErr != nil || code != 0) {
		// The worker was stopped: the job did not finish, so it is pending again.
		if err := w.putBack(j); err != nil {
			w.logf("job %s: cannot put back: %v", j.ID, err)
		}
		w.logf("job %s interrupted: back to pending", j.ID)
		return result{id: j.ID, interrupted: true}
	}
	now := time.Now().UTC()
	j.Finished, j.ExitCode = &now, &code
	state := queue.Done
	if code != 0 {
		state = queue.Failed
	}
	if runErr != nil {
		j.Error = runErr.Error()
	}
	if err := w.Store.Rewrite(queue.Running, j); err != nil {
		w.logf("job %s: cannot record result: %v", j.ID, err)
	}
	if err := w.Store.Move(queue.Running, state, j.ID); err != nil {
		w.logf("job %s: cannot move to %s: %v", j.ID, state, err)
	}
	w.logf("job %s %s (exit %d)", j.ID, state, code)
	w.writeStatus()
	return result{id: j.ID}
}

// exec runs the job's child process and returns its exit code. A job that
// cannot start gets code -1 and the error.
func (w *Worker) exec(ctx context.Context, j queue.Job) (int, error) {
	cmd, err := w.Command(j.Args)
	if err != nil {
		return -1, err
	}
	lf, err := os.OpenFile(w.Store.LogPath(j.ID), os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o644)
	if err != nil {
		return -1, err
	}
	defer lf.Close()
	cmd.Stdout, cmd.Stderr = lf, lf
	ownGroup(cmd)
	if err := cmd.Start(); err != nil {
		return -1, err
	}
	grace := w.StopGrace
	if grace <= 0 {
		grace = 60 * time.Second
	}
	done := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			// Stop softly first so the job (land run) can remove what it made;
			// kill only when it has not ended within the grace period.
			if err := softStop(cmd.Process); err != nil {
				w.logf("job %s: soft stop failed (%v); waiting the grace period, then killing", j.ID, err)
			}
			select {
			case <-done:
			case <-time.After(grace):
				w.logf("job %s: still running %s after the soft stop: killed", j.ID, grace)
				_ = cmd.Process.Kill()
			}
		case <-done:
		}
	}()
	err = cmd.Wait()
	close(done)
	if err == nil {
		return 0, nil
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.ExitCode(), nil
	}
	return -1, err
}
