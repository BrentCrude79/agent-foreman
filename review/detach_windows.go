//go:build windows

package review

import (
	"os"
	"syscall"
)

var sysSignal0 os.Signal = syscall.Signal(0)

// detachAttr starts a job without a visible console and outside this
// process's group, so it survives the command that launched it.
func detachAttr() *syscall.SysProcAttr {
	const createNoWindow, createNewProcessGroup = 0x08000000, 0x00000200
	return &syscall.SysProcAttr{CreationFlags: createNoWindow | createNewProcessGroup}
}
