package symbols

import (
	"go/ast"
	"go/parser"
	"go/token"
	"path"
	"regexp"
	"strconv"
	"strings"
)

// Symbol is one definition with its place.
type Symbol struct {
	Name string `json:"name"`
	Kind string `json:"kind"`
	File string `json:"file"`
	Line int    `json:"line"`
	Doc  string `json:"doc,omitempty"`
}

// Call is one call site by callee name; a Go package-qualified call has the
// callee "pkg.Name".
type Call struct {
	Name string `json:"name"`
	File string `json:"file"`
	Line int    `json:"line"`
}

var majorVer = regexp.MustCompile(`^v[0-9]+$`)

const maxDoc = 200

func clipDoc(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > maxDoc {
		s = s[:maxDoc]
	}
	return s
}

// ParseGo reads the top-level declarations and call sites of one Go file.
func ParseGo(file string, src []byte) ([]Symbol, []Call, error) {
	fset := token.NewFileSet()
	f, err := parser.ParseFile(fset, file, src, parser.ParseComments|parser.SkipObjectResolution)
	if f == nil {
		return nil, nil, err
	}
	var syms []Symbol
	add := func(name, kind string, pos token.Pos, doc *ast.CommentGroup) {
		if name == "_" || name == "" {
			return
		}
		d := ""
		if doc != nil {
			d = clipDoc(doc.Text())
		}
		syms = append(syms, Symbol{Name: name, Kind: kind, File: file, Line: fset.Position(pos).Line, Doc: d})
	}
	for _, d := range f.Decls {
		switch d := d.(type) {
		case *ast.FuncDecl:
			if d.Recv != nil && len(d.Recv.List) > 0 {
				add(recvName(d.Recv.List[0].Type)+"."+d.Name.Name, "method", d.Pos(), d.Doc)
			} else {
				add(d.Name.Name, "func", d.Pos(), d.Doc)
			}
		case *ast.GenDecl:
			kind := d.Tok.String()
			for _, s := range d.Specs {
				doc := d.Doc
				switch s := s.(type) {
				case *ast.TypeSpec:
					if s.Doc != nil {
						doc = s.Doc
					}
					add(s.Name.Name, kind, s.Pos(), doc)
				case *ast.ValueSpec:
					if s.Doc != nil {
						doc = s.Doc
					}
					for _, n := range s.Names {
						add(n.Name, kind, n.Pos(), doc)
					}
				}
			}
		}
	}
	// import names, to qualify calls into imported packages
	pkgs := map[string]bool{}
	for _, im := range f.Imports {
		p, _ := strconv.Unquote(im.Path.Value)
		name := path.Base(p)
		if majorVer.MatchString(name) && strings.Contains(p, "/") {
			name = path.Base(path.Dir(p))
		}
		if im.Name != nil {
			name = im.Name.Name
		}
		if name != "_" && name != "." {
			pkgs[name] = true
		}
	}
	var calls []Call
	ast.Inspect(f, func(n ast.Node) bool {
		ce, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		line := fset.Position(ce.Pos()).Line
		switch fn := ce.Fun.(type) {
		case *ast.Ident:
			calls = append(calls, Call{Name: fn.Name, File: file, Line: line})
		case *ast.SelectorExpr:
			if x, ok := fn.X.(*ast.Ident); ok && pkgs[x.Name] {
				calls = append(calls, Call{Name: x.Name + "." + fn.Sel.Name, File: file, Line: line})
			} else {
				calls = append(calls, Call{Name: fn.Sel.Name, File: file, Line: line})
			}
		}
		return true
	})
	return syms, calls, err
}

func recvName(e ast.Expr) string {
	switch t := e.(type) {
	case *ast.StarExpr:
		return recvName(t.X)
	case *ast.IndexExpr:
		return recvName(t.X)
	case *ast.IndexListExpr:
		return recvName(t.X)
	case *ast.Ident:
		return t.Name
	}
	return "?"
}

var ktDecl = regexp.MustCompile(`^\s*(?:(?:public|private|internal|protected|override|open|abstract|data|sealed|suspend|inline|enum|annotation|companion|const|lateinit|tailrec|operator|infix|external|value|fun)\s+)*?(fun|class|object|interface)\s+(?:<[^>]*>\s*)?([A-Za-z_][\w.]*)`)

// ParseKotlin finds fun, class, object and interface declarations with a
// regex, with the comment lines just above as the doc.
func ParseKotlin(file string, src []byte) []Symbol {
	lines := strings.Split(string(src), "\n")
	var syms []Symbol
	for i, l := range lines {
		m := ktDecl.FindStringSubmatch(l)
		if m == nil {
			continue
		}
		name := m[2]
		if k := strings.LastIndex(name, "."); k >= 0 {
			name = name[k+1:]
		}
		var doc []string
		for j := i - 1; j >= 0 && len(doc) < 4; j-- {
			t := strings.TrimSpace(lines[j])
			if strings.HasPrefix(t, "//") || strings.HasPrefix(t, "*") || strings.HasPrefix(t, "/**") || strings.HasSuffix(t, "*/") {
				doc = append([]string{strings.Trim(t, "/* ")}, doc...)
				continue
			}
			if strings.HasPrefix(t, "@") {
				continue
			}
			break
		}
		syms = append(syms, Symbol{Name: name, Kind: m[1], File: file, Line: i + 1, Doc: clipDoc(strings.Join(doc, " "))})
	}
	return syms
}

var mdHead = regexp.MustCompile(`^(#{1,6})\s+(.+?)\s*#*\s*$`)

// ParseMarkdown lists the headings with their line numbers, skipping code
// fences.
func ParseMarkdown(file string, src []byte) []Symbol {
	var syms []Symbol
	fence := false
	for i, l := range strings.Split(string(src), "\n") {
		l = strings.TrimRight(l, "\r")
		if strings.HasPrefix(strings.TrimSpace(l), "```") {
			fence = !fence
			continue
		}
		if fence {
			continue
		}
		if m := mdHead.FindStringSubmatch(l); m != nil {
			syms = append(syms, Symbol{Name: m[2], Kind: "heading", File: file, Line: i + 1})
		}
	}
	return syms
}
