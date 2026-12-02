package review

import (
	"fmt"
	"strings"
)

// Pick is the outcome for one review half: the reviewer that takes it, or the
// first busy candidate when every candidate is busy (Waiting).
type Pick struct {
	// Half is the 1-based position of the half in the grade's route.
	Half     int    `json:"half"`
	Reviewer string `json:"reviewer"`
	// Waiting: every candidate of the half is busy; Reviewer is the first of
	// them, and its job queues until a slot is free.
	Waiting bool   `json:"waiting,omitempty"`
	Reason  string `json:"reason"`
}

// Decision is the outcome of routing.
type Decision struct {
	Grade string   `json:"grade"`
	Picks []Pick   `json:"picks"`
	Notes []string `json:"notes,omitempty"`
}

// Route walks the grade's halves in order. In each half the first reviewer
// that is not busy takes it; busy returns "" for a free reviewer, else the
// reason it is busy. A reviewer takes at most one half of a plan (its brief
// and report are named after it), so a candidate already picked is skipped.
// A half whose candidates are all busy is kept as a waiting pick, never
// dropped; a half whose candidates all sit in earlier halves of this plan is
// noted as covered. An unknown grade is an error.
func Route(s Settings, grade string, busy func(reviewer string) string) (Decision, error) {
	d := Decision{Grade: grade}
	halves, ok := s.Routes[grade]
	if !ok {
		return d, fmt.Errorf("unknown grade %q (the routes table has: %s)", grade, strings.Join(s.Grades(), ", "))
	}
	if len(halves) == 0 {
		d.Notes = append(d.Notes, fmt.Sprintf("grade %s lists no reviewer: no outside review is planned", grade))
		return d, nil
	}
	chosen := map[string]bool{}
	for i, half := range halves {
		n := i + 1
		var skipped []string
		var firstBusy, firstBusyWhy string
		picked := false
		for _, name := range half {
			if chosen[name] {
				continue
			}
			why := busy(name)
			if why == "" {
				reason := fmt.Sprintf("half %d of %s", n, grade)
				if len(skipped) > 0 {
					reason += ": " + strings.Join(skipped, "; ") + ", so this reviewer instead"
				}
				d.Picks = append(d.Picks, Pick{Half: n, Reviewer: name, Reason: reason})
				chosen[name] = true
				picked = true
				break
			}
			skipped = append(skipped, name+" is busy ("+why+")")
			if firstBusy == "" {
				firstBusy, firstBusyWhy = name, why
			}
		}
		if picked {
			continue
		}
		if firstBusy == "" {
			d.Notes = append(d.Notes, fmt.Sprintf("half %d of %s: every reviewer listed is already planned in an earlier half", n, grade))
			continue
		}
		chosen[firstBusy] = true
		d.Picks = append(d.Picks, Pick{
			Half: n, Reviewer: firstBusy, Waiting: true,
			Reason: fmt.Sprintf("half %d of %s: every reviewer listed is busy; waiting for %s (%s)", n, grade, firstBusy, firstBusyWhy),
		})
		d.Notes = append(d.Notes, fmt.Sprintf("half %d of %s is waiting: every reviewer listed is busy (%s)", n, grade, strings.Join(skipped, "; ")))
	}
	return d, nil
}
