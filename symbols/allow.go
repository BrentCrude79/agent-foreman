// Package symbols builds a symbol map of the committed tree and answers
// "where is" questions from it plus git grep. It never reads the working
// directory of the repo and never opens a path outside an allowlist.
package symbols

import (
	"path"
	"strings"
)

// DefaultDeny names path parts that are never read, whatever else matches.
// It is what the allowlist runs on when the config leaves symbolsDeny out;
// SetDeny replaces it with the operator's own list.
var DefaultDeny = []string{"_private", ".key", ".env", ".properties", "node_modules", "vendor", "tmp/"}

// DefaultRoots is the allowlist the package runs on when the config leaves
// symbolsRoots out: every path the deny list lets through, the widest shape
// the allowlist has. A deployment should name its own roots instead.
var DefaultRoots = []string{"**"}

// denySubstrings and roots are the allowlist in force.
var (
	denySubstrings = append([]string(nil), DefaultDeny...)
	roots          = append([]string(nil), DefaultRoots...)
)

// SetRoots and SetDeny install the allowlist from the config's symbolsRoots
// and symbolsDeny keys; an empty list means "not set" and falls back to
// DefaultRoots and DefaultDeny. Call them once at startup, before indexing
// or searching anything.
func SetRoots(r []string) {
	roots = make([]string, 0, len(r))
	for _, p := range r {
		if strings.HasSuffix(p, "/") { // "internal/" means everything under it
			p += "**"
		}
		roots = append(roots, p)
	}
	if len(roots) == 0 {
		roots = DefaultRoots
	}
}

// SetDeny installs the deny substrings; see SetRoots. Allowed matches them
// against the lower-cased path, so they are lower-cased here: an entry the
// operator wrote in mixed case still matches.
func SetDeny(d []string) {
	denySubstrings = make([]string, 0, len(d))
	for _, s := range d {
		denySubstrings = append(denySubstrings, strings.ToLower(s))
	}
	if len(denySubstrings) == 0 {
		denySubstrings = DefaultDeny
	}
}

// Allowed reports whether a repo-relative path may be indexed or searched.
// It is an allowlist: a path is refused unless it matches one of the
// root patterns, and the deny substrings win over every allow rule. A root
// pattern is slash-separated and matched case-insensitively segment by
// segment: "*" stands for any characters inside one segment, so "docs/notes/*.md"
// is the markdown files directly in that folder, and "**" for any number of
// whole segments, so "internal/**" is everything under internal/.
func Allowed(p string) bool {
	p = strings.ReplaceAll(p, "\\", "/")
	if p == "" || strings.HasPrefix(p, "/") || strings.Contains(p, "..") || strings.Contains(p, ":") {
		return false
	}
	lp := strings.ToLower(p)
	for _, d := range denySubstrings {
		if strings.Contains(lp, d) {
			return false
		}
	}
	for _, r := range roots {
		if matchRoot(strings.Split(strings.ToLower(r), "/"), strings.Split(lp, "/")) {
			return true
		}
	}
	return false
}

// matchRoot reports whether the lower-case path segments seg match the
// lower-case pattern segments pat.
func matchRoot(pat, seg []string) bool {
	if len(pat) == 0 {
		return len(seg) == 0
	}
	switch pat[0] {
	case "**":
		// "**" may cover no segments at all, or any number of them.
		if matchRoot(pat[1:], seg) {
			return true
		}
		for i := 1; i <= len(seg); i++ {
			if matchRoot(pat[1:], seg[i:]) {
				return true
			}
		}
		return false
	case "*":
		if len(seg) == 0 {
			return false
		}
		return matchRoot(pat[1:], seg[1:])
	}
	return len(seg) > 0 && matchSeg(seg[0], pat[0]) && matchRoot(pat[1:], seg[1:])
}

// matchSeg reports whether one path segment matches one pattern segment,
// where "*" in the pattern stands for any characters within the segment.
func matchSeg(seg, pat string) bool {
	for i := 0; i < len(pat); i++ {
		if pat[i] != '*' {
			if i >= len(seg) || seg[i] != pat[i] {
				return false
			}
			continue
		}
		rest := pat[i+1:]
		for k := i; k <= len(seg); k++ {
			if matchSeg(seg[k:], rest) {
				return true
			}
		}
		return false
	}
	return len(seg) == len(pat)
}

// Lang is the parser used for a file, "" when the file is not indexable.
func Lang(p string) string {
	switch strings.ToLower(path.Ext(p)) {
	case ".go":
		return "go"
	case ".ts", ".tsx", ".js", ".jsx":
		return "ts"
	case ".kt":
		return "kotlin"
	case ".md":
		return "md"
	}
	return ""
}

// Indexable is Allowed plus a known language.
func Indexable(p string) bool { return Allowed(p) && Lang(p) != "" }

// IsDoc reports a documentation file.
func IsDoc(p string) bool { return Lang(p) == "md" }
