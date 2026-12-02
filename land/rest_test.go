package land

import (
	"context"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"

	"foreman/config"
)

func TestAnyUnderStar(t *testing.T) {
	if !anyUnder([]string{"x/y.go"}, "*") {
		t.Fatal("* must match any changed file")
	}
	if anyUnder(nil, "*") {
		t.Fatal("* with no changed files must not match")
	}
	if anyUnder([]string{"x/y.go"}, "app") || !anyUnder([]string{"app/y.go"}, "app") {
		t.Fatal("a plain prefix must keep working")
	}
}

func TestCoverRule(t *testing.T) {
	cases := []struct {
		pats []string
		rel  string
		want bool
	}{
		{[]string{"./a/b/..."}, "a/b", true},
		{[]string{"./a/b/..."}, "a/b/c/d", true},
		{[]string{"./a/b/..."}, "a/bc", false},
		{[]string{"./a/b/..."}, "a", false},
		{[]string{"./a/b"}, "a/b", true},
		{[]string{"./a/b/"}, "a/b", true},
		{[]string{"./a/b"}, "a/b/c", false},
		{[]string{"./..."}, "", true},
		{[]string{"./..."}, "x/y", true},
		{[]string{"."}, "", true},
		{[]string{"."}, "x", false},
		{[]string{"./a/b", "./c/..."}, "c/d", true},
		{nil, "a", false},
	}
	for _, c := range cases {
		if got := covered(c.pats, c.rel); got != c.want {
			t.Errorf("covered(%v, %q) = %v, want %v", c.pats, c.rel, got, c.want)
		}
	}
}

func TestRestPackagesSubtractsCoverageAndExclude(t *testing.T) {
	listed := []string{"m", "m/r", "m/r/x", "m/o", "m/o/deep", "m/tmp", "m/z"}
	re := regexp.MustCompile(`/tmp$|/tmp/`)
	rest, ex := restPackages("m", listed, re, []string{"./r/...", "./o"})
	want := []string{"", "o/deep", "z"}
	if !reflect.DeepEqual(rest, want) || ex != 1 {
		t.Fatalf("rest %v excluded %d, want %v 1", rest, ex, want)
	}
}

func TestCompressPatterns(t *testing.T) {
	cases := []struct {
		name      string
		all, rest []string
		want      []string
	}{
		{"everything", []string{"", "a", "a/b"}, []string{"", "a", "a/b"}, []string{"./..."}},
		{"covered subtree removed", []string{"", "x", "x/y", "z"}, []string{"", "z"}, []string{".", "./z/..."}},
		{"exact cover leaves children", []string{"x", "x/c1", "x/c2", "z"}, []string{"x/c1", "x/c2", "z"}, []string{"./x/c1/...", "./x/c2/...", "./z/..."}},
		{"dir is a package with children, only children rest", []string{"x", "x/c", "x/c/d"}, []string{"x/c", "x/c/d"}, []string{"./x/c/..."}},
		{"dir is a package with children, itself and one child", []string{"x", "x/c", "x/d"}, []string{"x", "x/c"}, []string{"./x", "./x/c/..."}},
		{"partly covered dir is not dotdotdot", []string{"a", "a/b", "a/c"}, []string{"a", "a/b"}, []string{"./a", "./a/b/..."}},
		{"nothing", []string{"a"}, nil, nil},
	}
	for _, c := range cases {
		got := compressPatterns(c.all, c.rest)
		if !reflect.DeepEqual(got, c.want) {
			t.Errorf("%s: got %v, want %v", c.name, got, c.want)
		}
	}
}

// The compression must claim exactly the rest set, never more.
func TestCompressNeverOverreaches(t *testing.T) {
	all := []string{"", "a", "a/b", "a/b/c", "d", "d/e", "f/g"}
	rest := []string{"a/b", "a/b/c", "d/e", "f/g"}
	pats := compressPatterns(all, rest)
	inRest := map[string]bool{}
	for _, r := range rest {
		inRest[r] = true
	}
	for _, p := range all {
		if claimed := covered(pats, p); claimed != inRest[p] {
			t.Errorf("package %q: claimed=%v inRest=%v (patterns %v)", p, claimed, inRest[p], pats)
		}
	}
}

func TestRestPatternsLengthLimit(t *testing.T) {
	// 400 sibling directories, each a package; every other one is covered
	// elsewhere, so nothing compresses and the list is long.
	var listed, others []string
	for i := 0; i < 400; i++ {
		d := "pkg/directory_with_a_long_name_xxxxx" + string(rune('a'+i%26)) + string(rune('a'+(i/26)%26)) + "/sub"
		listed = append(listed, "m/"+d)
		if i%2 == 0 {
			others = append(others, "./"+d)
		}
	}
	_, _, err := restPatterns("m", listed, nil, others)
	if err == nil || !strings.Contains(err.Error(), "characters") || !strings.Contains(err.Error(), "6000") {
		t.Fatalf("err %v, want the length failure naming the limit", err)
	}
	// with nothing covered the same set compresses to everything
	got, _, err := restPatterns("m", listed, nil, nil)
	if err != nil || !reflect.DeepEqual(got, []string{"./..."}) {
		t.Fatalf("got %v %v", got, err)
	}
}

func TestRestPatternsExcludeLeftOut(t *testing.T) {
	re := regexp.MustCompile(`/tmp$|/tmp/`)
	got, ex, err := restPatterns("m", []string{"m", "m/a", "m/tmp", "m/tmp/z"}, re, nil)
	// tmp is excluded, so the root cannot become ./...
	want := []string{".", "./a/..."}
	if err != nil || ex != 2 || !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v excluded %d err %v, want %v 2", got, ex, err, want)
	}
}

func restEnv(t *testing.T) *env {
	t.Helper()
	e := newEnv(t, config.Tag{Name: "default"})
	for p, pkg := range map[string]string{"r/x.go": "r", "o/x.go": "o", "tmp/x.go": "tmp", "z/y.go": "z", "z/w/q.go": "w"} {
		write(t, filepath.Join(e.repo, p), "package "+pkg+"\n")
	}
	git(t, e.repo, "add", "-A")
	git(t, e.repo, "commit", "-q", "-m", "more packages")
	e.baseSHA = git(t, e.repo, "rev-parse", "HEAD")
	e.cfg.Suites["rest"] = config.Suite{Kind: "go", Rest: true, GoFlags: []string{"-count=1"}, Timeout: "5m", Hosts: []string{"buildbox"}}
	if err := e.cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	return e
}

func TestDryRunComputesRestPatterns(t *testing.T) {
	e := restEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.out.Reset()
	code := e.land.Run(context.Background(), RunOptions{Label: "dr", Only: []string{"rest"}, DryRun: true, Refs: []string{br}})
	out := e.out.String()
	if code != ExitClean || !strings.Contains(out, "-timeout 5m . ./z/...") || !strings.Contains(out, "2 patterns") {
		t.Fatalf("exit %d\n%s", code, out)
	}
	e.noWorktree("dr")
}

func TestLandRunsRestSuiteWithComputedPackages(t *testing.T) {
	e := restEnv(t)
	br := e.branch("feat", map[string]string{"a.go": "package t\n\nvar A = 2\n"})
	e.scenario(rule{Match: `^ln-rs-build-default build `, Out: trailerOK}, rule{Match: `^ln-rs-vet-default vet `, Out: trailerOK},
		rule{Match: `^ln-rs-rest-default .* \. \./z/\.\.\.$`, Out: okStream("t", "TestA")})
	if code := e.run("rs", []string{"rest"}, br); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
}

func TestRestListFailureStopsTheRun(t *testing.T) {
	e := restEnv(t)
	br := e.branch("feat", map[string]string{"go.mod": "module t\n\nbogus directive\n"})
	e.scenario(rule{Match: `.`, Out: trailerOK})
	code := e.run("rl", []string{"rest"}, br)
	if code != ExitUsage || !strings.Contains(e.out.String(), "rest suite") {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	e.noWorktree("rl")
}
