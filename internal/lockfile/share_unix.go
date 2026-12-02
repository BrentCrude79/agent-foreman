//go:build !windows

package lockfile

// sharing reports the Windows errors for a file open in another process.
func sharing(error) bool { return false }
