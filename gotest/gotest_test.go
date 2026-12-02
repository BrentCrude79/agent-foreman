package gotest

import (
	"strings"
	"testing"
)

func parse(t *testing.T, s string) *Result {
	t.Helper()
	r, err := Parse(strings.NewReader(s))
	if err != nil {
		t.Fatal(err)
	}
	return r
}

const passStream = `{"Action":"start","Package":"x/a"}
{"Action":"run","Package":"x/a","Test":"TestOne"}
{"Action":"output","Package":"x/a","Test":"TestOne","Output":"=== RUN   TestOne\n"}
{"Action":"pass","Package":"x/a","Test":"TestOne","Elapsed":0.01}
{"Action":"pass","Package":"x/a","Elapsed":0.02}
buildbox-gotest: exit=0 seconds=12
`

const failStream = `{"Action":"run","Package":"x/a","Test":"TestBad"}
{"Action":"output","Package":"x/a","Test":"TestBad","Output":"    bad_test.go:12: got 1 want 2\n"}
{"Action":"output","Package":"x/a","Test":"TestBad","Output":"--- FAIL: TestBad (0.00s)\n"}
{"Action":"fail","Package":"x/a","Test":"TestBad","Elapsed":0}
{"Action":"run","Package":"x/a","Test":"TestGood"}
{"Action":"pass","Package":"x/a","Test":"TestGood","Elapsed":0}
{"Action":"fail","Package":"x/a","Elapsed":0.1}
`

func TestPass(t *testing.T) {
	r := parse(t, passStream)
	p := r.Packages["x/a"]
	if p.Status != Pass || len(r.FailedPackages()) != 0 {
		t.Fatalf("status %v failed %v", p.Status, r.FailedPackages())
	}
	if !r.HasTrailer || r.TrailerExit != 0 || r.Seconds() != 12 {
		t.Fatalf("trailer %+v", r)
	}
	if p.Tests["TestOne"].Output != nil {
		t.Fatal("passing test should keep no output")
	}
}

func TestFail(t *testing.T) {
	r := parse(t, failStream)
	p := r.Packages["x/a"]
	if got := p.FailedTop(); len(got) != 1 || got[0] != "TestBad" {
		t.Fatalf("failed %v", got)
	}
	lines := FailureLines(p.GroupOutput("TestBad"), 3)
	if len(lines) != 2 || !strings.Contains(lines[0], "bad_test.go:12") {
		t.Fatalf("lines %v", lines)
	}
	if !p.Failed() {
		t.Fatal("package should fail")
	}
}

func TestSubtestFailureFailsParent(t *testing.T) {
	r := parse(t, `{"Action":"run","Package":"p","Test":"TestA"}
{"Action":"run","Package":"p","Test":"TestA/sub"}
{"Action":"fail","Package":"p","Test":"TestA/sub"}
{"Action":"fail","Package":"p","Test":"TestA"}
{"Action":"fail","Package":"p"}
`)
	if got := r.Packages["p"].FailedTop(); len(got) != 1 || got[0] != "TestA" {
		t.Fatalf("%v", got)
	}
}

func TestPanicIncomplete(t *testing.T) {
	r := parse(t, `{"Action":"run","Package":"p","Test":"TestBoom"}
{"Action":"output","Package":"p","Test":"TestBoom","Output":"panic: runtime error: index out of range\n"}
{"Action":"output","Package":"p","Output":"FAIL\tp\t0.01s\n"}
{"Action":"fail","Package":"p","Elapsed":0.01}
`)
	p := r.Packages["p"]
	if got := p.IncompleteTop(); len(got) != 1 || got[0] != "TestBoom" {
		t.Fatalf("incomplete %v", got)
	}
	if lines := FailureLines(p.GroupOutput("TestBoom"), 3); len(lines) != 1 || !strings.HasPrefix(lines[0], "panic:") {
		t.Fatalf("%v", lines)
	}
}

func TestTimeoutNoPackageResult(t *testing.T) {
	r := parse(t, `{"Action":"run","Package":"p","Test":"TestSlow"}
{"Action":"output","Package":"p","Test":"TestSlow","Output":"panic: test timed out after 1m0s\n"}
`)
	p := r.Packages["p"]
	if p.Status != Incomplete || !p.Failed() {
		t.Fatalf("status %v", p.Status)
	}
	if got := p.IncompleteTop(); len(got) != 1 {
		t.Fatalf("%v", got)
	}
}

func TestBuildFailure(t *testing.T) {
	r := parse(t, `{"ImportPath":"p [p.test]","Action":"build-output","Output":"# p [p.test]\n"}
{"ImportPath":"p [p.test]","Action":"build-output","Output":"./a.go:3:1: undefined: x\n"}
{"ImportPath":"p [p.test]","Action":"build-fail"}
{"Action":"start","Package":"p"}
{"Action":"output","Package":"p","Output":"FAIL\tp [build failed]\n"}
{"Action":"fail","Package":"p","Elapsed":0}
`)
	var bf *Package
	for _, p := range r.FailedPackages() {
		if p.BuildFail {
			bf = p
		}
	}
	if bf == nil {
		t.Fatal("no build failure found")
	}
}

func TestRepeatedRunsFlaky(t *testing.T) {
	r := parse(t, `{"Action":"run","Package":"p","Test":"TestF"}
{"Action":"fail","Package":"p","Test":"TestF"}
{"Action":"run","Package":"p","Test":"TestF"}
{"Action":"pass","Package":"p","Test":"TestF"}
{"Action":"run","Package":"p","Test":"TestF"}
{"Action":"pass","Package":"p","Test":"TestF"}
{"Action":"fail","Package":"p"}
`)
	tt := r.Packages["p"].Tests["TestF"]
	if tt.Runs != 3 || tt.Passes != 2 || tt.Fails != 1 || tt.Status != Fail {
		t.Fatalf("%+v", tt)
	}
}

func TestRerunAllPass(t *testing.T) {
	var b strings.Builder
	for i := 0; i < 5; i++ {
		b.WriteString(`{"Action":"run","Package":"p","Test":"TestF"}` + "\n" + `{"Action":"pass","Package":"p","Test":"TestF"}` + "\n")
	}
	b.WriteString(`{"Action":"pass","Package":"p"}` + "\n")
	tt := parse(t, b.String()).Packages["p"].Tests["TestF"]
	if tt.Runs != 5 || tt.Passes != 5 || tt.Status != Pass {
		t.Fatalf("%+v", tt)
	}
}

func TestStrayAndNoTests(t *testing.T) {
	r := parse(t, "ssh: warning\n{not json\n"+`{"Action":"output","Package":"p","Output":"?   \tp\t[no test files]\n"}
{"Action":"skip","Package":"p"}
`)
	if len(r.Stray) != 2 {
		t.Fatalf("stray %v", r.Stray)
	}
	p := r.Packages["p"]
	if !p.NoTests || p.Status != Skip || p.Failed() {
		t.Fatalf("%+v", p)
	}
}

func TestFailureLinesFallbackTail(t *testing.T) {
	got := FailureLines([]string{"=== RUN x", "something", "other", "FAIL"}, 3)
	if len(got) != 2 || got[1] != "other" {
		t.Fatalf("%v", got)
	}
}

func TestOutputCap(t *testing.T) {
	var b strings.Builder
	b.WriteString(`{"Action":"run","Package":"p","Test":"T"}` + "\n")
	for i := 0; i < 1000; i++ {
		b.WriteString(`{"Action":"output","Package":"p","Test":"T","Output":"x\n"}` + "\n")
	}
	b.WriteString(`{"Action":"fail","Package":"p","Test":"T"}` + "\n")
	if n := len(parse(t, b.String()).Packages["p"].Tests["T"].Output); n != maxTestOutput {
		t.Fatalf("kept %d", n)
	}
}
