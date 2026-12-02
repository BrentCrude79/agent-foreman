package land

import "regexp"

// testNameRE is what a changed test file name may contain to be passed to a
// node test command (which on Windows runs through cmd.exe): letters, digits,
// dot, underscore, slash and dash.
var testNameRE = regexp.MustCompile(`^[A-Za-z0-9._/-]+$`)

// badTestNames returns the names outside testNameRE.
func badTestNames(names []string) []string {
	var bad []string
	for _, n := range names {
		if !testNameRE.MatchString(n) {
			bad = append(bad, n)
		}
	}
	return bad
}
