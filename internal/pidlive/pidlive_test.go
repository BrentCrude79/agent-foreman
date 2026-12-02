package pidlive

import (
	"os"
	"os/exec"
	"testing"
)

func TestAlive(t *testing.T) {
	if !Alive(os.Getpid()) {
		t.Fatal("own pid must be alive")
	}
	if Alive(0) || Alive(-3) {
		t.Fatal("non-positive pids are never alive")
	}
	cmd := exec.Command(os.Args[0], "-test.run=NONE")
	if err := cmd.Run(); err != nil {
		t.Fatal(err)
	}
	if Alive(cmd.Process.Pid) {
		t.Fatal("an exited child must not be alive")
	}
}

func TestStampAndSame(t *testing.T) {
	st, ok := Stamp(os.Getpid())
	if !ok {
		t.Skip("no process start time on this platform")
	}
	if st == 0 {
		t.Fatal("zero stamp")
	}
	if !Same(os.Getpid(), st) {
		t.Fatal("own pid with its own stamp must be the same")
	}
	if Same(os.Getpid(), st+1) {
		t.Fatal("a different stamp means a reused pid")
	}
	if !Same(os.Getpid(), 0) {
		t.Fatal("an unrecorded stamp falls back to Alive")
	}
	if Same(0, st) {
		t.Fatal("pid 0 is never the same")
	}
}
