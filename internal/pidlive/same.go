package pidlive

// Same reports whether pid is still the process that was recorded with stamp
// (from Stamp at its start): it is running and, when both stamps are known,
// they are equal. A pid that was reused after a reboot or by a later process
// is not the same. With stamp 0 (not recorded) or a current stamp that cannot
// be read, a running process counts as the same: the safe answer.
func Same(pid int, stamp int64) bool {
	if !Alive(pid) {
		return false
	}
	if stamp == 0 {
		return true
	}
	cur, ok := Stamp(pid)
	if !ok {
		return true
	}
	return cur == stamp
}
