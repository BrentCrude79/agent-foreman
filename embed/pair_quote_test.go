package embed

import (
	"os"
	"strings"
	"testing"
)

// unquotePS reads one PowerShell single-quoted string the way PowerShell does:
// a quote written twice stands for one quote.
func unquotePS(t *testing.T, q string) string {
	t.Helper()
	rs := []rune(q)
	if len(rs) < 2 || rs[0] != '\'' || rs[len(rs)-1] != '\'' {
		t.Fatalf("not single-quoted: %s", q)
	}
	isQ := func(r rune) bool {
		return r == '\'' || r == '\u2018' || r == '\u2019' || r == '\u201a' || r == '\u201b'
	}
	var out []rune
	in := rs[1 : len(rs)-1]
	for i := 0; i < len(in); i++ {
		if isQ(in[i]) {
			if i+1 >= len(in) || in[i+1] != in[i] {
				t.Fatalf("a lone quote ends the string early: %s", q)
			}
			i++
		}
		out = append(out, in[i])
	}
	return string(out)
}

func TestPsQuoteRoundTrips(t *testing.T) {
	for _, v := range []string{`plain`, `a$b`, `$(calc)`, `it's`, `say "hi"`, `C:\dir\file.gguf`, `\\host\share\`, "x\u2019; calc; \u2018y", "`n", "'; Remove-Item x; '"} {
		q, err := psQuote(v)
		if err != nil {
			t.Fatal(err)
		}
		if got := unquotePS(t, q); got != v {
			t.Errorf("%q round-tripped to %q (quoted %s)", v, got, q)
		}
	}
}

func TestPsQuoteRefusesLineBreaks(t *testing.T) {
	for _, v := range []string{"a\nb", "a\rb", "a\x00b"} {
		if _, err := psQuote(v); err == nil {
			t.Errorf("%q was not refused", v)
		}
	}
	if _, err := (PairOpts{EmbedModelFile: "a\nb"}).prefix("start"); err == nil {
		t.Error("prefix accepted a line break")
	}
	if _, err := (PairOpts{KeyFile: "k\r"}).keyScript(); err == nil {
		t.Error("keyScript accepted a line break")
	}
}

func TestPrefixQuotesEveryValue(t *testing.T) {
	p := PairOpts{EmbedModelFile: `e'$x.gguf`, RerankModelFile: `r"\.gguf`, ServerExe: `C:\a b\srv.exe`, ModelRoot: `C:\m`, KeyFile: `C:\k'.txt`, SkipGameCheck: true}
	s, err := p.prefix("start")
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{`$Mode='start'`, `$EmbedModelFile='e''$x.gguf'`, `$RerankModelFile='r"\.gguf'`,
		`$ServerExe='C:\a b\srv.exe'`, `$ModelRoot='C:\m'`, `$KeyFile='C:\k''.txt'`, `$SkipGameCheck=$true`} {
		if !strings.Contains(s, want) {
			t.Errorf("prefix lacks %s in %s", want, s)
		}
	}
	if !strings.HasSuffix(s, "\n") || strings.Count(s, "\n") != 1 {
		t.Errorf("prefix must be one line: %q", s)
	}
	s2, _ := PairOpts{}.prefix("status")
	if strings.Contains(s2, "SkipGameCheck") || strings.Contains(s2, "ServerExe") {
		t.Errorf("unset values must not be assigned: %s", s2)
	}
}

func TestPrefixMaxCardUsed(t *testing.T) {
	s, err := PairOpts{MaxCardUsedGB: 10.5}.prefix("start")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(s, "; $MaxCardUsedGB=10.5") {
		t.Errorf("the limit was not passed: %s", s)
	}
	if s0, _ := (PairOpts{}).prefix("start"); strings.Contains(s0, "MaxCardUsedGB") {
		t.Errorf("an unset limit must leave the script's own: %s", s0)
	}
	if !strings.Contains(pairScript, "if (-not $MaxCardUsedGB) { $MaxCardUsedGB = 12 }") ||
		!strings.Contains(pairScript, "if ($used -gt $MaxCardUsedGB)") {
		t.Error("pair.ps1 must default the limit to 12 and refuse above it")
	}
}

func TestKeyScriptPrefix(t *testing.T) {
	k, err := PairOpts{KeyFile: `C:\k'.txt`, ModelRoot: `C:\m`}.keyScript()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(k, "$KeyFile='C:\\k''.txt'; $ModelRoot='C:\\m'\n") {
		t.Errorf("keyScript prefix: %q", k)
	}
	if k0, _ := (PairOpts{}).keyScript(); k0 != keyScript {
		t.Error("an empty pair must send the bare key script")
	}
}

func TestPairScriptIsGenericAndNeedsServerExe(t *testing.T) {
	b, err := os.ReadFile("pair.ps1")
	if err != nil {
		t.Fatal(err)
	}
	s := strings.ToLower(string(b))
	for _, bad := range []string{"llm-" + "trial", "unsl" + "oth", "a" + "md", "od" + "in"} {
		if strings.Contains(s, bad) {
			t.Errorf("pair.ps1 still names %q", bad)
		}
	}
	for _, want := range []string{"$serverexe", "$skipgamecheck", "$modelroot"} {
		if !strings.Contains(s, want) {
			t.Errorf("pair.ps1 lacks %s", want)
		}
	}
	if pairScript != string(b) {
		t.Error("the embedded script is not pair.ps1")
	}
}
