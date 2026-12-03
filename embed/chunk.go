package embed

import (
	"go/ast"
	"go/parser"
	"go/token"
	"regexp"
	"strings"
)

// ChunkerVersion is part of the index identity: a change rebuilds everything.
const ChunkerVersion = 1

const (
	targetTokens = 450  // pack up to this many estimated tokens into one chunk
	maxTokens    = 500  // a unit larger than this is split
	maxChunkByte = 2800 // hard cap, so a chunk always fits the server batch
)

// estTokens is a cheap token estimate (about 3.3 bytes a token for code).
func estTokens(s string) int { return (len(s)*10 + 32) / 33 }

// Chunk is one piece of a file.
type Chunk struct {
	File  string `json:"f"`
	Line  int    `json:"l"` // first line, 1-based
	End   int    `json:"e"` // last line
	Kind  string `json:"k"` // code | doc | note
	Title string `json:"t"`
	Text  string `json:"x"`
	// piece is shared by the pieces of one text that was cut by bytes (0 for
	// an uncut chunk), so the build can scan the uncut text too. Not stored.
	piece int
}

// unit is a run of lines that should stay together when it fits.
type unit struct {
	start, end int // 0-based line indexes, end exclusive
	title      string
}

func joinLines(lines []string, a, b int) string { return strings.Join(lines[a:b], "\n") }

func isCommentLine(t string) bool {
	return strings.HasPrefix(t, "//") || strings.HasPrefix(t, "/*") || strings.HasPrefix(t, "*") || strings.HasPrefix(t, "@") || strings.HasPrefix(t, "#")
}

func firstCode(lines []string, a, b int) string {
	for i := a; i < b; i++ {
		t := strings.TrimSpace(lines[i])
		if t == "" || isCommentLine(t) {
			continue
		}
		if len(t) > 110 {
			t = t[:110]
			for len(t) > 0 && t[len(t)-1]&0xC0 == 0x80 {
				t = t[:len(t)-1]
			}
		}
		return t
	}
	return ""
}

// pack turns units into chunks: neighbours are merged up to targetTokens, an
// oversized unit is split at a blank line near targetTokens (or any line).
func pack(file, kind string, lines []string, units []unit) []Chunk {
	var out []Chunk
	cuts := 0
	emit := func(a, b int, title string) {
		for a < b && strings.TrimSpace(lines[a]) == "" {
			a++
		}
		for b > a && strings.TrimSpace(lines[b-1]) == "" {
			b--
		}
		if a >= b {
			return
		}
		text := joinLines(lines, a, b)
		piece := 0
		if len(text) > maxChunkByte {
			cuts++
			piece = cuts
		}
		for len(text) > maxChunkByte { // one very long line: cut by bytes
			cut := maxChunkByte
			for cut > 0 && text[cut]&0xC0 == 0x80 {
				cut--
			}
			out = append(out, Chunk{File: file, Line: a + 1, End: b, Kind: kind, Title: title, Text: text[:cut], piece: piece})
			text = text[cut:]
		}
		if strings.TrimSpace(text) != "" {
			out = append(out, Chunk{File: file, Line: a + 1, End: b, Kind: kind, Title: title, Text: text, piece: piece})
		}
	}
	curA, curB, curTok := -1, -1, 0
	curTitle := ""
	flush := func() {
		if curA >= 0 {
			emit(curA, curB, curTitle)
		}
		curA, curB, curTok, curTitle = -1, -1, 0, ""
	}
	for _, u := range units {
		tok := estTokens(joinLines(lines, u.start, u.end))
		if tok > maxTokens {
			flush()
			a := u.start
			for a < u.end {
				b, t := a, 0
				best := -1
				for b < u.end {
					t += estTokens(lines[b]) + 1
					b++
					if strings.TrimSpace(lines[b-1]) == "" && t >= targetTokens/2 {
						best = b
					}
					if t >= targetTokens {
						break
					}
				}
				if b < u.end && best > a {
					b = best
				}
				title := u.title
				if a > u.start {
					title += " (cont.)"
				}
				emit(a, b, title)
				a = b
			}
			continue
		}
		if curA >= 0 && curTok+tok > targetTokens {
			flush()
		}
		if curA < 0 {
			curA, curTitle = u.start, u.title
		}
		curB = u.end
		curTok += tok
	}
	flush()
	return out
}

// ChunkGo splits a Go file by declaration. A file that does not parse falls
// back to blank-line windows.
func ChunkGo(file string, src []byte) []Chunk {
	text := string(src)
	lines := strings.Split(text, "\n")
	fset := token.NewFileSet()
	f, err := parser.ParseFile(fset, file, src, parser.ParseComments|parser.SkipObjectResolution)
	if f == nil || err != nil {
		return ChunkWindows(file, "code", text)
	}
	var units []unit
	pkgStart := fset.Position(f.Package).Line - 1
	if f.Doc != nil {
		pkgStart = fset.Position(f.Doc.Pos()).Line - 1
	}
	units = append(units, unit{pkgStart, fset.Position(f.Package).Line, "package " + f.Name.Name})
	for _, d := range f.Decls {
		var doc *ast.CommentGroup
		switch x := d.(type) {
		case *ast.FuncDecl:
			doc = x.Doc
		case *ast.GenDecl:
			if x.Tok == token.IMPORT {
				continue
			}
			doc = x.Doc
		}
		start := fset.Position(d.Pos()).Line - 1
		if doc != nil {
			start = fset.Position(doc.Pos()).Line - 1
		}
		end := fset.Position(d.End()).Line
		if end > len(lines) {
			end = len(lines)
		}
		if start < 0 {
			start = 0
		}
		units = append(units, unit{start, end, firstCode(lines, start, end)})
	}
	return pack(file, "code", lines, units)
}

var reTopDecl = regexp.MustCompile(`^(?:export\s|function[\s*]|async\s|class\s|interface\s|type\s|const\s|let\s|var\s|enum\s|abstract\s|declare\s|module\.exports|fun\s|object\s|data\s|sealed\s|open\s|private\s|internal\s|public\s|protected\s|override\s|inline\s|suspend\s|val\s|companion\s)`)

// ChunkCurly splits TypeScript, JavaScript and Kotlin at declarations that
// start in column 0; the comment and annotation lines just above a
// declaration go with it.
func ChunkCurly(file string, src []byte) []Chunk {
	text := string(src)
	lines := strings.Split(text, "\n")
	var starts []int
	for i, l := range lines {
		if l == "" || l[0] == ' ' || l[0] == '\t' || !reTopDecl.MatchString(l) {
			continue
		}
		s := i
		for s > 0 {
			raw := lines[s-1]
			p := strings.TrimSpace(raw)
			if p != "" && isCommentLine(p) && (raw[0] != ' ' || strings.HasPrefix(p, "*")) {
				s--
				continue
			}
			break
		}
		if len(starts) == 0 || s > starts[len(starts)-1] {
			starts = append(starts, s)
		}
	}
	if len(starts) == 0 {
		return ChunkWindows(file, "code", text)
	}
	var units []unit
	if starts[0] > 0 {
		units = append(units, unit{0, starts[0], "header"})
	}
	for i, s := range starts {
		e := len(lines)
		if i+1 < len(starts) {
			e = starts[i+1]
		}
		units = append(units, unit{s, e, firstCode(lines, s, e)})
	}
	// a unit made only of imports, package and comment lines carries little
	var keep []unit
	for _, u := range units {
		onlyImports := true
		for i := u.start; i < u.end; i++ {
			t := strings.TrimSpace(lines[i])
			if t != "" && !strings.HasPrefix(t, "import ") && !strings.HasPrefix(t, "package ") && !strings.HasPrefix(t, "//") && !strings.HasPrefix(t, "'use ") && !strings.HasPrefix(t, "\"use ") {
				onlyImports = false
				break
			}
		}
		if !onlyImports {
			keep = append(keep, u)
		}
	}
	return pack(file, "code", lines, keep)
}

// ChunkWindows is the plain fallback: blank-line windows of about
// targetTokens, for files without a usable structure.
func ChunkWindows(file, kind, text string) []Chunk {
	lines := strings.Split(text, "\n")
	var units []unit
	a := 0
	for i := 0; i <= len(lines); i++ {
		if i == len(lines) || (strings.TrimSpace(lines[i]) == "" && i > a) {
			if i > a {
				units = append(units, unit{a, i, firstCode(lines, a, i)})
			}
			a = i + 1
		}
	}
	return pack(file, kind, lines, units)
}

var reHeading = regexp.MustCompile(`^(#{1,6})\s+(.+?)\s*#*\s*$`)

// ChunkMarkdown splits by heading (outside code fences). A tiny section
// merges with its neighbour and a long one is split at blank lines. The
// title is the heading path.
func ChunkMarkdown(file, kind, text string) []Chunk {
	lines := strings.Split(text, "\n")
	var units []unit
	var stack []string
	var levels []int
	inFence := false
	cur := -1
	curTitle := "preamble"
	flush := func(end int) {
		if cur >= 0 && end > cur {
			units = append(units, unit{cur, end, curTitle})
		}
	}
	cur = 0
	for i, l := range lines {
		t := strings.TrimSpace(l)
		if strings.HasPrefix(t, "```") || strings.HasPrefix(t, "~~~") {
			inFence = !inFence
		}
		if inFence {
			continue
		}
		m := reHeading.FindStringSubmatch(l)
		if m == nil {
			continue
		}
		flush(i)
		lv := len(m[1])
		for len(levels) > 0 && levels[len(levels)-1] >= lv {
			levels = levels[:len(levels)-1]
			stack = stack[:len(stack)-1]
		}
		levels = append(levels, lv)
		stack = append(stack, m[2])
		cur = i
		curTitle = strings.Join(stack, " > ")
		if len(curTitle) > 140 {
			curTitle = curTitle[len(curTitle)-140:]
			for len(curTitle) > 0 && curTitle[0]&0xC0 == 0x80 {
				curTitle = curTitle[1:]
			}
		}
	}
	flush(len(lines))
	return pack(file, kind, lines, units)
}
