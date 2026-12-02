package embed

import (
	"context"
	"strings"
	"testing"
)

// Settings the model host would misread are refused before ssh runs: an
// option-like host, a double quote or trailing backslash in any path, and a
// model file name that is not a plain name in models\.
func TestPairSettingsThatWouldBreakTheCommandLineAreRefused(t *testing.T) {
	ok := PairOpts{Host: "gpu-box", ServerExe: `C:\llama\llama-server.exe`, ModelRoot: `D:\models-root`, KeyFile: `D:\k\pair-key.txt`,
		EmbedModelFile: "embed.gguf", RerankModelFile: "rerank.gguf"}
	if err := ok.check(); err != nil {
		t.Fatalf("ordinary settings refused: %v", err)
	}
	bad := map[string]func(p *PairOpts){
		"empty host":         func(p *PairOpts) { p.Host = "" },
		"option host":        func(p *PairOpts) { p.Host = "-oProxyCommand=calc" },
		"spaced host":        func(p *PairOpts) { p.Host = "gpu box" },
		"quote in exe":       func(p *PairOpts) { p.ServerExe = `C:\x" --host 0.0.0.0 "` },
		"quote in model":     func(p *PairOpts) { p.EmbedModelFile = `x.gguf" --host 0.0.0.0 "` },
		"quote in root":      func(p *PairOpts) { p.ModelRoot = `D:\r"x` },
		"trailing slash key": func(p *PairOpts) { p.KeyFile = `D:\k\` },
		"model in a folder":  func(p *PairOpts) { p.RerankModelFile = `..\..\other.gguf` },
		"model with slash":   func(p *PairOpts) { p.EmbedModelFile = "sub/x.gguf" },
		"model with drive":   func(p *PairOpts) { p.EmbedModelFile = "C:x.gguf" },
		"model dot dot":      func(p *PairOpts) { p.EmbedModelFile = ".." },
	}
	for name, f := range bad {
		p := ok
		f(&p)
		if err := p.check(); err == nil {
			t.Errorf("%s: accepted", name)
		} else if strings.Contains(err.Error(), "ProxyCommand") || strings.Contains(err.Error(), "0.0.0.0") {
			t.Errorf("%s: the error prints the value: %v", name, err)
		}
		if _, code, err := p.Run(context.Background(), "status"); err == nil || code != 1 {
			t.Errorf("%s: Run went ahead (code %d)", name, code)
		}
	}
}

// The memory refusal fails closed: an unreadable counter is refused before
// the limit is compared (a missing reading must never count as 0 GB).
func TestPairScriptRefusesWhenGraphicsMemoryIsUnknown(t *testing.T) {
	unknown := strings.Index(pairScript, "if ($null -eq $used) { \"REFUSED:")
	limit := strings.Index(pairScript, "if ($used -gt $MaxCardUsedGB)")
	if unknown < 0 || limit < 0 || unknown > limit {
		t.Fatal("the pair script does not refuse an unknown graphics memory reading before the limit check")
	}
	if !strings.Contains(pairScript, "if (-not $s) { return $null }") {
		t.Fatal("GpuUsedGB does not report a missing counter as unknown")
	}
}
