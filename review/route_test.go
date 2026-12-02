package review

import (
	"strings"
	"testing"
)

// busyMap builds a Route busy function from reviewer -> reason.
func busyMap(m map[string]string) func(string) string {
	return func(n string) string { return m[n] }
}

func picks(d Decision) string {
	var out []string
	for _, p := range d.Picks {
		s := p.Reviewer
		if p.Waiting {
			s += "(waiting)"
		}
		out = append(out, s)
	}
	return strings.Join(out, ",")
}

func TestRouteFirstFreeReviewerTakesTheHalf(t *testing.T) {
	s, _ := testSettings(t, t.TempDir())
	d, err := Route(s, "G1", busyMap(nil))
	if err != nil {
		t.Fatal(err)
	}
	if got := picks(d); got != "rev-a,rev-b" {
		t.Errorf("picks %q, want rev-a,rev-b (first of each half)", got)
	}
	if d.Picks[0].Half != 1 || d.Picks[1].Half != 2 {
		t.Errorf("halves: %+v", d.Picks)
	}
	if len(d.Notes) != 0 {
		t.Errorf("notes on a free route: %v", d.Notes)
	}
}

func TestRouteSkipsABusyReviewer(t *testing.T) {
	s, _ := testSettings(t, t.TempDir())
	d, err := Route(s, "G1", busyMap(map[string]string{"rev-b": "slots full: 4 of 4 in use"}))
	if err != nil {
		t.Fatal(err)
	}
	if got := picks(d); got != "rev-a,rev-c" {
		t.Errorf("picks %q, want rev-a,rev-c", got)
	}
	if !strings.Contains(d.Picks[1].Reason, "rev-b is busy (slots full: 4 of 4 in use)") {
		t.Errorf("the reason does not say why rev-b was skipped: %q", d.Picks[1].Reason)
	}
}

func TestRouteWaitingWhenEveryReviewerIsBusy(t *testing.T) {
	s, _ := testSettings(t, t.TempDir())
	d, err := Route(s, "G1", busyMap(map[string]string{"rev-b": "hold file present", "rev-c": "slots full: 4 of 4 in use"}))
	if err != nil {
		t.Fatal(err)
	}
	if got := picks(d); got != "rev-a,rev-b(waiting)" {
		t.Errorf("picks %q: a half with every reviewer busy must be kept as waiting, never dropped", got)
	}
	if len(d.Notes) != 1 || !strings.Contains(d.Notes[0], "half 2 of G1 is waiting") {
		t.Errorf("notes: %v", d.Notes)
	}
}

func TestRouteUnknownGradeIsRefused(t *testing.T) {
	s, _ := testSettings(t, t.TempDir())
	_, err := Route(s, "S9", busyMap(nil))
	if err == nil || !strings.Contains(err.Error(), `unknown grade "S9"`) || !strings.Contains(err.Error(), "G1, G2, G3") {
		t.Errorf("error: %v", err)
	}
}

func TestRouteEmptyGradeAndAlreadyPlanned(t *testing.T) {
	s, _ := testSettings(t, t.TempDir())
	d, err := Route(s, "G3", busyMap(nil))
	if err != nil || len(d.Picks) != 0 || len(d.Notes) != 1 {
		t.Errorf("empty grade: %v %+v", err, d)
	}
	// G2 = [[rev-a,rev-b],[rev-b]]: with rev-a busy rev-b takes half 1, so half 2
	// has nobody left to add.
	d, err = Route(s, "G2", busyMap(map[string]string{"rev-a": "hold file present"}))
	if err != nil {
		t.Fatal(err)
	}
	if got := picks(d); got != "rev-b" {
		t.Errorf("picks %q, want rev-b once", got)
	}
	if len(d.Notes) != 1 || !strings.Contains(d.Notes[0], "already planned in an earlier half") {
		t.Errorf("notes: %v", d.Notes)
	}
	// With everything free, rev-a takes half 1 and rev-b is still free for half 2.
	d, _ = Route(s, "G2", busyMap(nil))
	if got := picks(d); got != "rev-a,rev-b" {
		t.Errorf("all free: %q", got)
	}
}

// The grade names come from the table: nothing is hard-coded.
func TestRouteGradeNamesComeFromTheTable(t *testing.T) {
	s, _ := testSettings(t, t.TempDir())
	s.Routes = map[string][][]string{"banana": {{"rev-c"}}}
	d, err := Route(s, "banana", busyMap(nil))
	if err != nil || picks(d) != "rev-c" {
		t.Errorf("%v %+v", err, d)
	}
	if _, err := Route(s, "G1", busyMap(nil)); err == nil {
		t.Error("a grade that is not in the table was accepted")
	}
}
