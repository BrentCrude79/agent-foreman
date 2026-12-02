package symbols

import (
	"context"
	"fmt"
	"io"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// Question is one fixed evaluation question.
type Question struct {
	N        int
	Text     string
	Expected string
}

var (
	reQ   = regexp.MustCompile(`^Q(\d+)\.\s+(.+)$`)
	reExp = regexp.MustCompile(`^expected:\s*(\S+)\s*$`)
)

// ParseQuestions reads the "Qn. text" / "expected: path" pairs.
func ParseQuestions(text string) ([]Question, error) {
	var qs []Question
	var cur *Question
	for _, l := range strings.Split(text, "\n") {
		l = strings.TrimRight(l, "\r")
		if m := reQ.FindStringSubmatch(l); m != nil {
			n, _ := strconv.Atoi(m[1])
			qs = append(qs, Question{N: n, Text: m[2]})
			cur = &qs[len(qs)-1]
		} else if m := reExp.FindStringSubmatch(l); m != nil {
			if cur == nil || cur.Expected != "" {
				return nil, fmt.Errorf("expected line without a question: %q", l)
			}
			cur.Expected = m[1]
		}
	}
	for _, q := range qs {
		if q.Expected == "" {
			return nil, fmt.Errorf("question Q%d has no expected file", q.N)
		}
	}
	if len(qs) == 0 {
		return nil, fmt.Errorf("no questions found")
	}
	return qs, nil
}

func rankOf(files []string, want string) int {
	for i, f := range files {
		if f == want {
			return i + 1
		}
	}
	return 0
}

func fmtRank(r int) string {
	if r == 0 {
		return "miss"
	}
	return strconv.Itoa(r)
}

// BaselineRanks ranks files for a question by plain grep alone: git grep -c
// over the question's terms, files by matching-line count.
func BaselineRanks(ctx context.Context, o Options, question string) ([]string, error) {
	terms := Terms(question)
	rev := o.Rev
	if rev == "" {
		rev = "master"
	}
	m, err := o.Repo.GrepCount(ctx, rev, terms, Indexable)
	if err != nil {
		return nil, err
	}
	files := make([]string, 0, len(m))
	for f := range m {
		files = append(files, f)
	}
	sort.Slice(files, func(i, j int) bool {
		if m[files[i]] != m[files[j]] {
			return m[files[i]] > m[files[j]]
		}
		return files[i] < files[j]
	})
	return files, nil
}

// EvalTotals is the summary of one evaluation.
type EvalTotals struct {
	Questions    int
	GrepTop8     int
	ForemanTop8  int
	GrepFound    int
	ForemanFound int
	EmbedTop8    int
	EmbedFound   int
	MergedTop8   int
	MergedFound  int
}

// Eval runs the questions in file through plain grep and through Search and
// prints the table.
func Eval(ctx context.Context, o Options, file string, w io.Writer) (EvalTotals, error) {
	data, err := os.ReadFile(file)
	if err != nil {
		return EvalTotals{}, err
	}
	qs, err := ParseQuestions(string(data))
	if err != nil {
		return EvalTotals{}, err
	}
	if o.Index == nil {
		idx, _, err := LoadNewest(o.IndexDir)
		if err != nil {
			return EvalTotals{}, err
		}
		o.Index = idx
	}
	o.K = 50
	o.Scope = "code"
	o.NotesRoot = ""
	var t EvalTotals
	hdr := fmt.Sprintf("%-4s %-8s %-8s", "Q", "grep", "foreman")
	if o.EmbedRank != nil {
		hdr += fmt.Sprintf(" %-8s", "embed")
	}
	if o.MergedRank != nil {
		hdr += fmt.Sprintf(" %-8s", "merged")
	}
	fmt.Fprintln(w, hdr+" expected")
	for _, q := range qs {
		gfiles, gerr := BaselineRanks(ctx, o, q.Text)
		gr := 0
		if gerr == nil {
			gr = rankOf(gfiles, q.Expected)
		}
		out := Search(ctx, o, q.Text)
		var ffiles []string
		for _, r := range out.Results {
			ffiles = append(ffiles, r.File)
		}
		fr := rankOf(ffiles, q.Expected)
		t.Questions++
		if gr > 0 {
			t.GrepFound++
		}
		if gr > 0 && gr <= 8 {
			t.GrepTop8++
		}
		if fr > 0 {
			t.ForemanFound++
		}
		if fr > 0 && fr <= 8 {
			t.ForemanTop8++
		}
		row := fmt.Sprintf("Q%-3d %-8s %-8s", q.N, fmtRank(gr), fmtRank(fr))
		if o.EmbedRank != nil {
			er := rankOf(o.EmbedRank(ctx, q.Text), q.Expected)
			if er > 0 {
				t.EmbedFound++
			}
			if er > 0 && er <= 8 {
				t.EmbedTop8++
			}
			row += fmt.Sprintf(" %-8s", fmtRank(er))
		}
		if o.MergedRank != nil {
			mr := rankOf(o.MergedRank(ctx, q.Text), q.Expected)
			if mr > 0 {
				t.MergedFound++
			}
			if mr > 0 && mr <= 8 {
				t.MergedTop8++
			}
			row += fmt.Sprintf(" %-8s", fmtRank(mr))
		}
		fmt.Fprintln(w, row+" "+q.Expected)
	}
	fmt.Fprintf(w, "top 8: grep alone %d/%d, foreman search %d/%d (found anywhere in the first 50: grep %d, foreman %d)\n",
		t.GrepTop8, t.Questions, t.ForemanTop8, t.Questions, t.GrepFound, t.ForemanFound)
	if o.EmbedRank != nil {
		fmt.Fprintf(w, "top 8 with embed: %d/%d (found anywhere in the first 50: %d)\n", t.EmbedTop8, t.Questions, t.EmbedFound)
	}
	if o.MergedRank != nil {
		fmt.Fprintf(w, "top 8 with merged: %d/%d (found anywhere in the first 50: %d)\n", t.MergedTop8, t.Questions, t.MergedFound)
	}
	return t, nil
}
