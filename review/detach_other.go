//go:build !windows

package review

import (
	"os"
	"syscall"
)

var sysSignal0 os.Signal = syscall.Signal(0)

func detachAttr() *syscall.SysProcAttr { return &syscall.SysProcAttr{Setpgid: true} }
