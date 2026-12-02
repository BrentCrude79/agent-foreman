package land

import (
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"strconv"

	"foreman/internal/pidlive"
)

// "Owner" in this file, in the lock file and in the flow is the process that
// holds a worktree or a lock, never a person.
//
// A land run records itself in <worktree>.owner beside its worktree for its
// whole life. A later run with the same label that finds the worktree still
// there, with an owner file whose process is gone, knows the earlier run died
// and removes the leftover the safe way (junctions first). A worktree without
// an owner file (-keep, or made by hand) is never touched.

type ownerFile struct {
	Pid   int   `json:"pid"`
	Stamp int64 `json:"stamp,omitempty"`
}

func ownerPath(wt string) string { return wt + ".owner" }

// errOwnerHeld: another run holds the label's owner file.
var errOwnerHeld = errors.New("another run with this label holds it (or its owner file is unreadable)")

// claimOwner records this process in <wt>.owner. The file is created with
// O_EXCL, so two runs with one label cannot both hold it: the second finds
// the first's file and refuses while that process lives. A file whose process
// is gone, with no worktree beside it, is a run that died before its worktree
// existed or after it was removed; it is removed and the claim tried once more.
// (A dead run's file beside a worktree is reclaimLeftover's case.)
func claimOwner(wt string) error {
	err := createOwner(wt)
	if !errors.Is(err, fs.ErrExist) {
		return err
	}
	if _, lerr := os.Lstat(wt); lerr == nil {
		return errOwnerHeld
	}
	if dead, _ := leftoverOwnerDead(wt); !dead {
		return errOwnerHeld
	}
	removeOwner(wt)
	if err := createOwner(wt); errors.Is(err, fs.ErrExist) {
		return errOwnerHeld
	} else {
		return err
	}
}

func createOwner(wt string) error {
	o := ownerFile{Pid: os.Getpid()}
	if st, ok := pidlive.Stamp(o.Pid); ok {
		o.Stamp = st
	}
	b, _ := json.Marshal(o)
	f, err := os.OpenFile(ownerPath(wt), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	_, err = f.Write(b)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		removeOwner(wt)
	}
	return err
}

func removeOwner(wt string) { _ = os.Remove(ownerPath(wt)) }

// removeOwnerIfOurs removes <wt>.owner only while it names this process, so a
// run never deletes the record of another run that holds the worktree.
func removeOwnerIfOurs(wt string) {
	b, err := os.ReadFile(ownerPath(wt))
	if err != nil {
		return
	}
	var o ownerFile
	if json.Unmarshal(b, &o) == nil && o.Pid == os.Getpid() {
		removeOwner(wt)
	}
}

// leftoverOwnerDead reports whether wt has an owner file whose process is gone
// (or was never the recorded one). Unreadable or missing owner: false.
func leftoverOwnerDead(wt string) (dead bool, pid int) {
	b, err := os.ReadFile(ownerPath(wt))
	if err != nil {
		return false, 0
	}
	var o ownerFile
	if json.Unmarshal(b, &o) != nil || o.Pid <= 0 {
		return false, 0
	}
	return !pidlive.Same(o.Pid, o.Stamp), o.Pid
}

// reclaimLeftover removes the worktree of a dead run. It returns true when the
// path is free afterwards.
func (l *Land) reclaimLeftover(_ context.Context, wt string) bool {
	dead, pid := leftoverOwnerDead(wt)
	if !dead {
		return false
	}
	l.printf("land: %s was left by a run (pid %s) that is gone; removing it\n", wt, strconv.Itoa(pid))
	l.cleanup(wt, nil)
	if _, err := os.Lstat(wt); err == nil {
		return false
	}
	removeOwner(wt)
	return true
}
