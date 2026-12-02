package land

import (
	"context"
	"fmt"
	"strings"
	"testing"
)

type fakeGit struct {
	branches map[string][]string // branch -> commits base..branch
	commits  map[string]string   // name -> sha
}

func (f fakeGit) Resolve(_ context.Context, rev string) (string, error) {
	if s, ok := f.commits[rev]; ok {
		return s, nil
	}
	return "", fmt.Errorf("cannot resolve %q", rev)
}
func (f fakeGit) IsBranch(_ context.Context, ref string) bool { _, ok := f.branches[ref]; return ok }
func (f fakeGit) RevList(_ context.Context, _, ref string) ([]string, error) {
	return f.branches[ref], nil
}

func TestPlanPicksBranchVsCommit(t *testing.T) {
	g := fakeGit{
		branches: map[string][]string{"feat": {"c1", "c2", "c3"}},
		commits:  map[string]string{"abc": "c9"},
	}
	got, err := PlanPicks(context.Background(), g, "base", []string{"feat", "abc"})
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || !got[0].Branch || strings.Join(got[0].Commits, ",") != "c1,c2,c3" {
		t.Fatalf("%+v", got)
	}
	if got[1].Branch || strings.Join(got[1].Commits, ",") != "c9" {
		t.Fatalf("%+v", got[1])
	}
}

func TestPlanPicksOrderAndDedupe(t *testing.T) {
	g := fakeGit{branches: map[string][]string{"a": {"c1", "c2"}}, commits: map[string]string{"c2": "c2", "c3": "c3"}}
	got, err := PlanPicks(context.Background(), g, "base", []string{"c3", "a", "c2"})
	if err == nil {
		t.Fatalf("a ref that adds nothing new must be an error, got %+v", got)
	}
	got, err = PlanPicks(context.Background(), g, "base", []string{"c3", "a"})
	if err != nil || got[0].Commits[0] != "c3" || got[1].Ref != "a" {
		t.Fatalf("%v %+v", err, got)
	}
}

func TestPlanPicksErrors(t *testing.T) {
	g := fakeGit{branches: map[string][]string{"empty": {}}, commits: map[string]string{}}
	for _, refs := range [][]string{nil, {"nope"}, {"empty"}, {"--upload-pack=x"}} {
		if _, err := PlanPicks(context.Background(), g, "b", refs); err == nil {
			t.Fatalf("refs %v should fail", refs)
		}
	}
}
