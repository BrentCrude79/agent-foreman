package land

import (
	"strings"
	"testing"

	"foreman/config"
)

// A BuildOnly tag is built and vetted but runs no go suite; every other tag
// runs every selected go suite.
func TestBuildOnlyTagRunsNoSuite(t *testing.T) {
	e := newEnv(t, config.Tag{Name: "default", BuildOnly: true}, config.Tag{Name: "lab", Tags: "lab_only"})
	jobs, _, _, err := e.land.selection(nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != 2 {
		t.Fatalf("jobs = %d, want 2 (alpha and other under lab only)", len(jobs))
	}
	for _, j := range jobs {
		if j.Tag.Name != "lab" {
			t.Fatalf("suite %s ran under build-only tag %s", j.Suite, j.Tag.Name)
		}
	}
	e.scenario(buildOK,
		rule{Match: `^ln-\w+-alpha-`, Out: okStream("t/r", "TestA")},
		rule{Match: `^ln-\w+-other-`, Out: okStream("t/o", "TestB")})
	if code := e.run("bo", nil, e.branch("bo", map[string]string{"r/x.go": "package r\n"})); code != 0 {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	v := e.verdict("bo")
	for _, want := range []string{"build+vet default", "build+vet lab", "suite alpha/lab", "suite other/lab"} {
		if !strings.Contains(v, want) {
			t.Fatalf("verdict lacks %q:\n%s", want, v)
		}
	}
	if strings.Contains(v, "suite alpha/default") || strings.Contains(v, "suite other/default") {
		t.Fatalf("verdict ran a suite under the build-only tag:\n%s", v)
	}
}
