package symbols

import "testing"

// SetDeny lower-cases its entries because Allowed lower-cases the path: an
// entry written in mixed case must still deny.
func TestSetDenyLowercasesEntries(t *testing.T) {
	t.Cleanup(func() { SetDeny(nil); SetRoots(nil) })
	SetRoots([]string{"internal/**"})
	SetDeny([]string{"SeCrEt"})
	if Allowed("internal/secret/x.go") || Allowed("internal/SECRET/x.go") {
		t.Fatal("a mixed-case deny entry did not deny")
	}
	if !Allowed("internal/other/x.go") {
		t.Fatal("an unrelated path was denied")
	}
}
