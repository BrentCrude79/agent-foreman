// Package embed is the embedding stage of foreman search: it chunks the
// files the stage-1 allowlist admits plus the notes folder, scans every chunk
// before it may leave this machine (failing closed), embeds the survivors
// on the model host through an SSH-forwarded loopback llama-server, keeps the
// vectors in an atomically swapped index and answers a question by cosine
// top 50 plus a rerank.
package embed

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"regexp"
	"strings"
	"unicode/utf8"
)

// Drop reasons. Only these names are ever printed or stored, never the text
// that matched.
const (
	ReasonPEM     = "pem-header"
	ReasonJWT     = "jwt"
	ReasonNamed   = "named-secret-value"
	ReasonPrefix  = "token-prefix"
	ReasonRun     = "long-token-run"
	ReasonEmail   = "email"
	ReasonIP      = "ip-address"
	ReasonDeny    = "deny-word"
	ReasonBinary  = "unclassifiable"
	ReasonTooLong = "oversize"
)

var (
	rePEM    = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]+-----`)
	reJWT    = regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*`)
	rePrefix = regexp.MustCompile(`\b(?:AKIA|ASIA)[0-9A-Z]{16}\b|\bgh[pousr]_[A-Za-z0-9]{20,}|\bsk-[A-Za-z0-9_-]{20,}|\bxox[abprs]-[A-Za-z0-9-]{10,}|\bAIza[0-9A-Za-z_-]{30,}|(?i:\bbearer)\s+[A-Za-z0-9._~+/=-]{16,}`)
	// name = value, name := value, name: value where the name carries key,
	// token, secret or password. Group 1 is an optional opening quote, group 2
	// the value.
	reNamed = regexp.MustCompile(`(?i)[a-z0-9_]*(?:key|token|secret|passw(?:or)?d|pwd)[a-z0-9_]*\x5c?["']?\s*(?:=|:=|:)\s*(\x5c?["'` + "`" + `]?)([^\s"'` + "`" + `\x5c,;)}\]]{4,})`)
	reRun   = regexp.MustCompile(`[A-Za-z0-9+/_=-]{32,}`)
	reEmail = regexp.MustCompile(`[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}`)
	reIPv4  = regexp.MustCompile(`\b\d{1,3}(?:\.\d{1,3}){3}\b`)
	// full form (8 groups) or a compressed form with "::".
	reIPv6 = regexp.MustCompile(`(?i)(?:\b[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){7}\b|\b[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6}::(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})?|(?:^|[\s(\[=])::(?:1|[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){1,6}))`)
)

func isHex(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F') {
			return false
		}
	}
	return len(s) > 0
}

// tokenLike reports whether one 32+ character run looks random: all hex; any
// of + or = (base64); at least 4 digits in 3+ separate groups with both letter cases; or a segment
// (split on _ - and camelCase boundaries) of 12+ characters mixing letters and
// digits. Ordinary camelCase or snake_case names and test names pass. A run
// whose only separator is "/" is a path and is judged part by part.
func tokenLike(m string) bool {
	if len(m) < 32 {
		return false
	}
	if isHex(m) {
		return true
	}
	if strings.ContainsAny(m, "+=") {
		return true
	}
	if strings.Contains(m, "/") {
		for _, part := range strings.Split(m, "/") {
			if len(part) >= 32 && tokenLike(part) {
				return true
			}
		}
		return false
	}
	digits, groups, up, low := 0, 0, false, false
	for i := 0; i < len(m); i++ {
		c := m[i]
		switch {
		case c >= '0' && c <= '9':
			digits++
			if i == 0 || m[i-1] < '0' || m[i-1] > '9' {
				groups++
			}
		case c >= 'a' && c <= 'z':
			low = true
		case c >= 'A' && c <= 'Z':
			up = true
		}
	}
	if digits >= 4 && groups >= 3 && up && low {
		return true
	}
	return mixedSegment(m)
}

// mixedSegment reports a 12+ character segment (split on _ - and lower-to-
// upper camelCase boundaries, and a digit before a capitalised word) that mixes letters and digits.
func mixedSegment(m string) bool {
	start := 0
	check := func(end int) bool {
		seg := m[start:end]
		if len(seg) < 12 {
			return false
		}
		var d, l bool
		for i := 0; i < len(seg); i++ {
			c := seg[i]
			if c >= '0' && c <= '9' {
				d = true
			} else if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' {
				l = true
			}
		}
		return d && l
	}
	for i := 0; i < len(m); i++ {
		c := m[i]
		if c == '_' || c == '-' {
			if check(i) {
				return true
			}
			start = i + 1
		} else if i > 0 && c >= 'A' && c <= 'Z' && (m[i-1] >= 'a' && m[i-1] <= 'z' || m[i-1] >= '0' && m[i-1] <= '9' && i+1 < len(m) && m[i+1] >= 'a' && m[i+1] <= 'z') {
			if check(i) {
				return true
			}
			start = i
		}
	}
	return check(len(m))
}

// RulesVersion is part of the index identity, through Scanner.Hash: bump it
// on every change to what Check lets out, so the next build rebuilds
// everything and search refuses an index scanned under older rules.
// TestRulesVersionPinned fails when a rule pattern changes without a bump.
const RulesVersion = 2

// Scanner is the gate every chunk passes before it may leave this machine.
type Scanner struct {
	deny    []*regexp.Regexp // the common deny-word list
	denyDoc []*regexp.Regexp // added for documents and notes
	// Hash identifies the loaded lists and RulesVersion (a change forces a
	// full rebuild).
	Hash string
}

func loadWords(path string) ([]*regexp.Regexp, []byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	defer f.Close()
	var out []*regexp.Regexp
	var raw []byte
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		raw = append(raw, sc.Bytes()...)
		raw = append(raw, '\n')
		w := strings.TrimSpace(sc.Text())
		if w == "" || strings.HasPrefix(w, "#") {
			continue
		}
		out = append(out, wordPattern(w))
	}
	return out, raw, sc.Err()
}

// wordPattern matches w case-insensitively as a whole word. Go's \b knows only
// ASCII letters, digits and _, so a \b beside any other edge character (an
// accented or CJK letter, punctuation) would never match; such an edge gets no
// boundary at all, which can only match more often, never less.
func wordPattern(w string) *regexp.Regexp {
	p := regexp.QuoteMeta(w)
	first, _ := utf8.DecodeRuneInString(w)
	last, _ := utf8.DecodeLastRuneInString(w)
	if asciiWord(first) {
		p = `\b` + p
	}
	if asciiWord(last) {
		p += `\b`
	}
	return regexp.MustCompile(`(?i)` + p)
}

func asciiWord(r rune) bool {
	return r == '_' || r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z'
}

// NewScanner loads the two deny-word lists (one word per line, # comments,
// whole-word and case-insensitive) at run time. It fails when either file
// cannot be read, so the gate never runs open. The words are held in compiled
// patterns only and are never printed or stored.
func NewScanner(denyFile, denyDocFile string) (*Scanner, error) {
	a, rawA, err := loadWords(denyFile)
	if err != nil {
		return nil, fmt.Errorf("deny-word list unreadable: %v", err)
	}
	if len(a) == 0 {
		// An empty list is most likely one that was never written.
		return nil, fmt.Errorf("deny-word list has no words")
	}
	b, rawB, err := loadWords(denyDocFile)
	if err != nil {
		return nil, fmt.Errorf("deny-word list (documents) unreadable: %v", err)
	}
	return &Scanner{deny: a, denyDoc: b, Hash: listHash(rawA, rawB, RulesVersion)}, nil
}

func listHash(rawA, rawB []byte, rules int) string {
	h := sha256.New()
	h.Write(rawA)
	h.Write([]byte{0})
	h.Write(rawB)
	fmt.Fprintf(h, "\x00rules %d", rules)
	return hex.EncodeToString(h.Sum(nil))[:16]
}

// Check returns "" for a clean chunk or the reason name of the first rule it
// trips. doc selects the longer deny list (documents and notes).
func (s *Scanner) Check(text string, doc bool) string {
	if !utf8.ValidString(text) || strings.IndexByte(text, 0) >= 0 {
		return ReasonBinary
	}
	if rePEM.MatchString(text) {
		return ReasonPEM
	}
	if reJWT.MatchString(text) {
		return ReasonJWT
	}
	if rePrefix.MatchString(text) {
		return ReasonPrefix
	}
	for _, m := range reNamed.FindAllStringSubmatch(text, -1) {
		quoted, val := m[1] != "", m[2]
		if !doc {
			// code: only a quoted string literal of 8+ characters; an
			// identifier or call expression passes.
			if quoted && len(val) >= 8 {
				return ReasonNamed
			}
			continue
		}
		if quoted {
			return ReasonNamed
		}
		hasDigit := strings.ContainsAny(val, "0123456789")
		if hasDigit && len(val) >= 8 {
			return ReasonNamed
		}
	}
	for _, m := range reRun.FindAllString(text, -1) {
		if tokenLike(m) {
			return ReasonRun
		}
	}
	if reEmail.MatchString(text) {
		return ReasonEmail
	}
	if reIPv4.MatchString(text) || reIPv6.MatchString(text) {
		return ReasonIP
	}
	for _, re := range s.deny {
		if re.MatchString(text) {
			return ReasonDeny
		}
	}
	if doc {
		for _, re := range s.denyDoc {
			if re.MatchString(text) {
				return ReasonDeny
			}
		}
	}
	return ""
}

var (
	reMaskIP  = regexp.MustCompile(`\b\d{1,3}(?:\.\d{1,3}){3}\b`)
	reMaskRun = regexp.MustCompile(`[A-Fa-f0-9]{32,}`)
)

// Redact masks the key, IPv4 addresses and long hex runs in a message that
// may be printed or logged.
func Redact(s, key string) string {
	if key != "" {
		s = strings.ReplaceAll(s, key, "<key>")
	}
	s = reMaskIP.ReplaceAllString(s, "x.x.x.x")
	return reMaskRun.ReplaceAllString(s, "<hex>")
}
