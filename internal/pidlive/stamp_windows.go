package pidlive

import "syscall"

// Stamp returns the process creation time of pid as an opaque number (a
// Windows FILETIME turned into Unix nanoseconds). ok is false when it cannot
// be read. Two processes that had the same id at different times have
// different stamps.
func Stamp(pid int) (int64, bool) {
	if pid <= 0 {
		return 0, false
	}
	h, err := syscall.OpenProcess(processQueryLimitedInformation, false, uint32(pid))
	if err != nil {
		return 0, false
	}
	defer syscall.CloseHandle(h)
	var creation, exit, kernel, user syscall.Filetime
	if err := syscall.GetProcessTimes(h, &creation, &exit, &kernel, &user); err != nil {
		return 0, false
	}
	return creation.Nanoseconds(), true
}
