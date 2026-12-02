package symbols

import (
	"strings"
	"unicode"
)

var stopwords = func() map[string]bool {
	m := map[string]bool{}
	for _, w := range strings.Fields(`where what which how does do is are was were be the a an of to in on at for from by with and or not no
		it its this that these those as when who why can could should would may might will has have had into than then so if but we our
		up out over only also there their them they any all some each one still after before while whose about via`) {
		m[w] = true
	}
	return m
}()

// splitWords breaks s at non-alphanumerics, snake_case and camelCase
// boundaries (HTTPServer -> http, server) and lower-cases the parts.
func splitWords(s string) []string {
	var out []string
	var cur []rune
	flush := func() {
		if len(cur) > 0 {
			out = append(out, strings.ToLower(string(cur)))
			cur = cur[:0]
		}
	}
	rs := []rune(s)
	for i, r := range rs {
		if !unicode.IsLetter(r) && !unicode.IsDigit(r) {
			flush()
			continue
		}
		if len(cur) > 0 && unicode.IsUpper(r) {
			prev := rs[i-1]
			if unicode.IsLower(prev) {
				flush()
			} else if unicode.IsUpper(prev) && i+1 < len(rs) && unicode.IsLower(rs[i+1]) {
				flush()
			}
		}
		cur = append(cur, r)
	}
	flush()
	return out
}

func stem(w string) string {
	if len(w) > 3 && strings.HasSuffix(w, "s") && !strings.HasSuffix(w, "ss") {
		return w[:len(w)-1]
	}
	return w
}

// Tokenise returns the search terms of text: lower-case words with camelCase
// and snake_case split, a light plural stem, stopwords and one-letter words
// dropped. Order is kept and repeats are kept.
func Tokenise(s string) []string {
	var out []string
	for _, w := range splitWords(s) {
		if len(w) < 2 || stopwords[w] {
			continue
		}
		out = append(out, stem(w))
	}
	return out
}

// Terms is Tokenise with repeats removed.
func Terms(s string) []string {
	seen := map[string]bool{}
	var out []string
	for _, t := range Tokenise(s) {
		if !seen[t] {
			seen[t] = true
			out = append(out, t)
		}
	}
	return out
}

// tokenSet is the stemmed word set of an identifier, path or comment.
func tokenSet(s string) map[string]bool {
	m := map[string]bool{}
	for _, w := range splitWords(s) {
		m[stem(w)] = true
	}
	return m
}
