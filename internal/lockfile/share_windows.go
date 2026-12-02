package lockfile

import "errors"

import "syscall"

// sharing reports the Windows errors for a file open in another process.
func sharing(err error) bool {
	var en syscall.Errno
	if errors.As(err, &en) {
		return en == 32 || en == 33 // ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION
	}
	return false
}
