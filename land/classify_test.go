package land

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"foreman/gotest"
)

func parse(t *testing.T, s string) *gotest.Result {
	t.Helper()
	r, err := gotest.Parse(strings.NewReader(s))
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func failEv(pkg, test string) string {
	return `{"Action":"run","Package":"` + pkg + `","Test":"` + test + `"}
{"Action":"output","Package":"` + pkg + `","Test":"` + test + `","Output":"    x_test.go:1: boom\n"}
{"Action":"fail","Package":"` + pkg + `","Test":"` + test + `"}
`
}

func passEv(pkg, test string) string {
	return `{"Action":"run","Package":"` + pkg + `","Test":"` + test + `"}
{"Action":"pass","Package":"` + pkg + `","Test":"` + test + `"}
`
}

func baseFrom(t *testing.T, s string) *SuiteBase { return NewSuiteBase("buildbox", parse(t, s)) }

func TestTriageKnownVsSuspect(t *testing.T) {
	base := baseFrom(t, failEv("p", "TestOld")+passEv("p", "TestNewly")+`{"Action":"fail","Package":"p"}`+"\n")
	cur := parse(t, failEv("p", "TestOld")+failEv("p", "TestNewly")+`{"Action":"fail","Package":"p"}`+"\n")
	known, sus, pk := Triage("other", "default", "buildbox", cur, base)
	if len(known) != 1 || known[0].Test != "TestOld" || known[0].Class != ClassKnown {
		t.Fatalf("known %+v", known)
	}
	if len(sus) != 1 || sus[0].Test != "TestNewly" || sus[0].Class != ClassNew {
		t.Fatalf("suspects %+v", sus)
	}
	if len(pk) != 0 {
		t.Fatalf("pkg %+v", pk)
	}
	if len(sus[0].Lines) == 0 || !strings.Contains(sus[0].Lines[0], "x_test.go:1") {
		t.Fatalf("lines %v", sus[0].Lines)
	}
}

func TestTriageNoBaselineEverythingSuspect(t *testing.T) {
	cur := parse(t, failEv("p", "TestA")+`{"Action":"fail","Package":"p"}`+"\n")
	known, sus, _ := Triage("s", "default", "buildbox", cur, nil)
	if len(known) != 0 || len(sus) != 1 {
		t.Fatalf("%v %v", known, sus)
	}
}

func TestTriageBaselineOtherPackageDoesNotCount(t *testing.T) {
	base := baseFrom(t, failEv("q", "TestA")+`{"Action":"fail","Package":"q"}`+"\n")
	cur := parse(t, failEv("p", "TestA")+`{"Action":"fail","Package":"p"}`+"\n")
	known, sus, _ := Triage("s", "default", "buildbox", cur, base)
	if len(known) != 0 || len(sus) != 1 {
		t.Fatalf("same test name in another package must not be known: %v %v", known, sus)
	}
}

func TestTriagePanicIsPackageFailureNew(t *testing.T) {
	cur := parse(t, `{"Action":"output","Package":"p","Output":"panic: init failed\n"}
{"Action":"fail","Package":"p"}
`)
	known, sus, pk := Triage("s", "default", "buildbox", cur, nil)
	if len(known) != 0 || len(sus) != 0 || len(pk) != 1 || !pk[0].IsNew() || !pk[0].Package {
		t.Fatalf("%v %v %v", known, sus, pk)
	}
	if len(pk[0].Lines) == 0 || !strings.HasPrefix(pk[0].Lines[0], "panic:") {
		t.Fatalf("%v", pk[0].Lines)
	}
}

func TestTriagePackageFailureKnownWhenBaseHadIt(t *testing.T) {
	stream := `{"Action":"output","Package":"p","Output":"panic: init failed\n"}
{"Action":"fail","Package":"p"}
`
	known, _, pk := Triage("s", "default", "buildbox", parse(t, stream), baseFrom(t, stream))
	if len(known) != 1 || len(pk) != 0 {
		t.Fatalf("%v %v", known, pk)
	}
}

func TestTriageBuildFailureNew(t *testing.T) {
	cur := parse(t, `{"ImportPath":"p [p.test]","Action":"build-output","Output":"./a.go:3:1: undefined: x\n"}
{"ImportPath":"p [p.test]","Action":"build-fail"}
{"Action":"output","Package":"p","Output":"FAIL\tp [build failed]\n"}
{"Action":"fail","Package":"p"}
`)
	_, _, pk := Triage("s", "default", "buildbox", cur, nil)
	if len(pk) == 0 {
		t.Fatal("build failure must be NEW")
	}
	for _, f := range pk {
		if !f.IsNew() {
			t.Fatalf("%+v", f)
		}
	}
}

func TestTriageTimeoutIncompleteTestIsSuspect(t *testing.T) {
	cur := parse(t, `{"Action":"run","Package":"p","Test":"TestSlow"}
{"Action":"output","Package":"p","Test":"TestSlow","Output":"panic: test timed out after 1m0s\n"}
`)
	_, sus, _ := Triage("s", "default", "buildbox", cur, nil)
	if len(sus) != 1 || sus[0].Test != "TestSlow" {
		t.Fatalf("%v", sus)
	}
}

func rerun(n int, fails int, test string) string {
	var b strings.Builder
	for i := 0; i < n; i++ {
		b.WriteString(`{"Action":"run","Package":"p","Test":"` + test + `"}` + "\n")
		if i < fails {
			b.WriteString(`{"Action":"output","Package":"p","Test":"` + test + `","Output":"    y_test.go:9: still bad\n"}` + "\n")
			b.WriteString(`{"Action":"fail","Package":"p","Test":"` + test + `"}` + "\n")
		} else {
			b.WriteString(`{"Action":"pass","Package":"p","Test":"` + test + `"}` + "\n")
		}
	}
	b.WriteString(`{"Action":"pass","Package":"p"}` + "\n")
	return b.String()
}

func suspect() Finding {
	return Finding{Suite: "s", Tag: "default", Pkg: "p", Test: "TestF", Class: ClassNew}
}

func TestJudgeRerunFlakyWhenAllPass(t *testing.T) {
	f := JudgeRerun(suspect(), parse(t, rerun(5, 0, "TestF")), 5)
	if f.Class != ClassFlaky || f.Passes != 5 || f.Runs != 5 {
		t.Fatalf("%+v", f)
	}
}

func TestJudgeRerunNewWhenAnyFails(t *testing.T) {
	for _, fails := range []int{1, 3, 5} {
		f := JudgeRerun(suspect(), parse(t, rerun(5, fails, "TestF")), 5)
		if f.Class != ClassNew || !f.Rerun {
			t.Fatalf("fails=%d: %+v", fails, f)
		}
		if len(f.Lines) == 0 || !strings.Contains(f.Lines[0], "y_test.go:9") {
			t.Fatalf("lines %v", f.Lines)
		}
	}
}

func TestJudgeRerunNewWhenTestDidNotRun(t *testing.T) {
	f := JudgeRerun(suspect(), parse(t, `{"Action":"output","Package":"p","Output":"testing: warning: no tests to run\n"}
{"Action":"pass","Package":"p"}
`), 5)
	if f.Class != ClassNew {
		t.Fatalf("a rerun that ran nothing proves nothing: %+v", f)
	}
}

func TestJudgeRerunNewWhenTooFewRuns(t *testing.T) {
	f := JudgeRerun(suspect(), parse(t, rerun(2, 0, "TestF")), 5)
	if f.Class != ClassNew {
		t.Fatalf("2 of 5 runs must not be flaky: %+v", f)
	}
}

func TestJudgeRerunNewWhenNoPackage(t *testing.T) {
	f := JudgeRerun(suspect(), parse(t, "ssh: gone\n"), 5)
	if f.Class != ClassNew {
		t.Fatalf("%+v", f)
	}
}

func TestJudgeRerunNewOnBuildFail(t *testing.T) {
	f := JudgeRerun(suspect(), parse(t, `{"ImportPath":"p","Action":"build-fail"}
{"Action":"output","Package":"p","Output":"FAIL\tp [build failed]\n"}
{"Action":"fail","Package":"p"}
`), 5)
	if f.Class != ClassNew {
		t.Fatalf("%+v", f)
	}
}

func TestBaselineSaveLoadAndNewestFallback(t *testing.T) {
	dir := t.TempDir()
	b1 := &Baseline{Rev: "aaaaaaaaaaaaaaaaaaaa", Suites: map[string]*SuiteBase{"s/default": baseFrom(t, failEv("p", "TestOld")+`{"Action":"fail","Package":"p"}`+"\n")}}
	b2 := &Baseline{Rev: "bbbbbbbbbbbbbbbbbbbb", Suites: map[string]*SuiteBase{}}
	p1, err := SaveBaseline(dir, b1)
	if err != nil {
		t.Fatal(err)
	}
	if filepath.Base(p1) != "aaaaaaaaaa.json" {
		t.Fatalf("name %s", p1)
	}
	p2, _ := SaveBaseline(dir, b2)
	old := time.Now().Add(-time.Hour)
	if err := os.Chtimes(p1, old, old); err != nil {
		t.Fatal(err)
	}
	got, note, err := LoadBaseline(dir, "aaaaaaaaaaaaaaaaaaaa")
	if err != nil || note != "" || got.Rev != b1.Rev || !got.Suites["s/default"].Packages["p"].failing("TestOld") {
		t.Fatalf("exact: %v %q %+v", err, note, got)
	}
	got, note, err = LoadBaseline(dir, "cccccccccccccccccccc")
	if err != nil || note != "baseline from bbbbbbbbbb" || got.Rev != b2.Rev {
		t.Fatalf("fallback: %v %q %+v (p2=%s)", err, note, got, p2)
	}
	got, note, err = LoadBaseline(filepath.Join(dir, "none"), "x")
	if err != nil || got != nil || note != "" {
		t.Fatalf("none: %v %q %v", err, note, got)
	}
}

func TestTriageKnownTestDoesNotHideNewPackageFailure(t *testing.T) {
	panicEv := `{"Action":"output","Package":"p","Output":"panic: teardown failed\n"}` + "\n"
	base := baseFrom(t, failEv("p", "TestOld")+`{"Action":"fail","Package":"p"}`+"\n")
	cur := parse(t, failEv("p", "TestOld")+panicEv+`{"Action":"fail","Package":"p"}`+"\n")
	known, sus, pk := Triage("s", "default", "buildbox", cur, base)
	if len(known) != 1 || len(sus) != 0 || len(pk) != 1 || !pk[0].IsNew() || !pk[0].Package {
		t.Fatalf("known %v suspects %v pkg %v", known, sus, pk)
	}
	// the same package-level failure in the base is known
	base2 := baseFrom(t, failEv("p", "TestOld")+panicEv+`{"Action":"fail","Package":"p"}`+"\n")
	if _, _, pk := Triage("s", "default", "buildbox", cur, base2); len(pk) != 0 {
		t.Fatalf("a package-level failure the base had is known: %v", pk)
	}
	// a plain failing known test with no package-level output stays known only
	plain := parse(t, failEv("p", "TestOld")+`{"Action":"fail","Package":"p"}`+"\n")
	if k, _, pk := Triage("s", "default", "buildbox", plain, base); len(k) != 1 || len(pk) != 0 {
		t.Fatalf("%v %v", k, pk)
	}
}
