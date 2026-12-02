//go:build windows

package worker

import (
	"os"
	"os/exec"
	"syscall"
)

const createNewProcessGroup = 0x00000200

// ownGroup starts the child in its own process group, so a console break aimed
// at it reaches it and nothing else.
func ownGroup(cmd *exec.Cmd) {
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.CreationFlags |= createNewProcessGroup
}

// softStop sends CTRL_BREAK to the child's process group. An error means the
// signal could not be delivered; the caller still waits out the grace period
// and then kills.
func softStop(p *os.Process) error {
	dll, err := syscall.LoadDLL("kernel32.dll")
	if err != nil {
		return err
	}
	proc, err := dll.FindProc("GenerateConsoleCtrlEvent")
	if err != nil {
		return err
	}
	const ctrlBreak = 1
	r, _, e := proc.Call(ctrlBreak, uintptr(p.Pid))
	if r == 0 {
		return e
	}
	return nil
}
