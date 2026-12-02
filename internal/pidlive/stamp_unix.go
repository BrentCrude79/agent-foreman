//go:build !windows

package pidlive

import (
	"os"
	"strconv"
	"strings"
)

// Stamp returns the process start time of pid (clock ticks since boot, from
// /proc/<pid>/stat) as an opaque number. ok is false where /proc is not there
// or the file cannot be parsed.
func Stamp(pid int) (int64, bool) {
	if pid <= 0 {
		return 0, false
	}
	b, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return 0, false
	}
	s := string(b)
	// The command name is in parentheses and may contain spaces: field 22
	// (starttime) is the 20th after the last ")".
	i := strings.LastIndex(s, ")")
	if i < 0 {
		return 0, false
	}
	f := strings.Fields(s[i+1:])
	if len(f) < 20 {
		return 0, false
	}
	v, err := strconv.ParseInt(f[19], 10, 64)
	if err != nil {
		return 0, false
	}
	return v, true
}
