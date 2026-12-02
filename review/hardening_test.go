package review

import "testing"

// A review set or reviewer name becomes a file or folder name: a Windows
// device name (nul, con, aux, prn, com1-9, lpt1-9) would open the device.
func TestWindowsDeviceNamesAreRefused(t *testing.T) {
	for _, n := range []string{"nul", "con", "aux", "prn", "com1", "com9", "lpt1", "lpt9"} {
		if ValidName(n) {
			t.Errorf("review name %q accepted", n)
		}
		if err := (Reviewer{Name: n, Argv: []string{"x"}}).validate(); err == nil {
			t.Errorf("reviewer name %q accepted", n)
		}
	}
	for _, n := range []string{"com", "com0", "console", "nulls", "lpt10", "auxiliary", "rev-a"} {
		if !ValidName(n) {
			t.Errorf("ordinary name %q refused", n)
		}
	}
}

// A brief-only reviewer never gets template lines naming a local path, a
// Linux home folder included.
func TestBriefDropsHomeFolderLines(t *testing.T) {
	in := "keep one\nread /home/someone/notes/x.md first\nkeep two\nor ~/notes\n"
	if got := withoutLocalPathLines(in); got != "keep one\nkeep two\n" {
		t.Errorf("got %q", got)
	}
}
