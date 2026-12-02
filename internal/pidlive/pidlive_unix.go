//go:build !windows

// Package pidlive answers one question: is a process id still running.
package pidlive

import (
	"errors"
	"syscall"
)

// Alive reports whether a process with this id is running. A process owned by
// another user (EPERM) is treated as alive.
func Alive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}
