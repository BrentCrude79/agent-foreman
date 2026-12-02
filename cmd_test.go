package main

import (
	"bytes"
	"encoding/json"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"foreman/config"
	"foreman/slots"
)

// The worker has no listening port: no non-test source file may open one.
func TestNoListeningPortAnywhere(t *testing.T) {
	banned := []string{"net.Listen", "ListenAndServe", "ListenPacket", "http.Server"}
	n := 0
	err := filepath.WalkDir(".", func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		n++
		b, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		for _, s := range banned {
			if bytes.Contains(b, []byte(s)) {
				t.Errorf("%s mentions %s: foreman opens no listening port", path, s)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if n < 10 {
		t.Fatalf("walked only %d source files: the walk is not covering the module", n)
	}
}

func tempConfig(t *testing.T) (cfgPath, out string) {
	dir := t.TempDir()
	out = filepath.Join(dir, "out")
	c := map[string]any{
		"repo": filepath.Join(dir, "repo"), "worktrees": filepath.Join(dir, "wt"), "out": out,
		"hosts": map[string]any{
			"buildbox": map[string]any{"runner": []string{"x"}, "slots": map[string]int{"heavy": 2}},
			"desktop":  map[string]any{"local": true, "slots": map[string]int{"gotest": 3}},
			"glm":      map[string]any{"local": true, "slots": map[string]int{"review": 1}},
		},
	}
	b, _ := json.Marshal(c)
	cfgPath = filepath.Join(dir, "config.json")
	if err := os.WriteFile(cfgPath, b, 0o644); err != nil {
		t.Fatal(err)
	}
	return
}

func call(args ...string) (int, string, string) {
	var o, e bytes.Buffer
	code := run(args, &o, &e)
	return code, o.String(), e.String()
}

func TestQueueCommandsRefuseWorkerAndQueue(t *testing.T) {
	cfg, out := tempConfig(t)
	for _, bad := range [][]string{{"worker", "run"}, {"queue", "list"}, {"nosuch"}} {
		code, _, errs := call(append([]string{"queue", "add", "-config", cfg, "--"}, bad...)...)
		if code == 0 {
			t.Errorf("queue add -- %v must be refused", bad)
		}
		if errs == "" {
			t.Errorf("a refusal must say why")
		}
	}
	if _, err := os.Stat(filepath.Join(out, "queue", "pending")); err == nil {
		ents, _ := os.ReadDir(filepath.Join(out, "queue", "pending"))
		if len(ents) != 0 {
			t.Fatal("a refused job was written")
		}
	}
	code, o, e := call("queue", "add", "-config", cfg, "-id", "j1", "-note", "hi", "--", "land", "run", "-label", "x", "abc123")
	if code != 0 {
		t.Fatalf("add failed: %d %s", code, e)
	}
	if !strings.Contains(o, "queued j1") {
		t.Fatalf("add output %q", o)
	}
	code, o, _ = call("queue", "list", "-config", cfg)
	if code != 0 || !strings.Contains(o, "j1") || !strings.Contains(o, "land run -label x abc123") || !strings.Contains(o, "# hi") {
		t.Fatalf("list output %q", o)
	}
	if code, _, _ = call("queue", "cancel", "-config", cfg, "j1"); code != 0 {
		t.Fatal("cancel failed")
	}
	if code, _, _ = call("queue", "cancel", "-config", cfg, "j1"); code == 0 {
		t.Fatal("cancelling a missing job must fail")
	}
	if _, o, _ = call("queue", "list", "-config", cfg); !strings.Contains(o, "empty") {
		t.Fatalf("list after cancel: %q", o)
	}
}

func TestStatusReadsSlotFoldersWithoutAWorker(t *testing.T) {
	cfgPath, out := tempConfig(t)
	cfg, err := config.Load(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	f := slots.NewFile(filepath.Join(out, "slots"), cfg.SlotLimits(), "unit test holder", nil)
	rel, err := f.Acquire(t.Context(), "glm", "review")
	if err != nil {
		t.Fatal(err)
	}
	defer rel()
	code, o, e := call("status", "-config", cfgPath)
	if code != 0 {
		t.Fatalf("status: %d %s", code, e)
	}
	for _, want := range []string{"worker:  not running", "glm/review", "1/1 held", "unit test holder", "buildbox/heavy", "0/2 held", "desktop/gotest"} {
		if !strings.Contains(o, want) {
			t.Errorf("status output lacks %q:\n%s", want, o)
		}
	}
	code, o, _ = call("status", "-config", cfgPath, "-json")
	var st map[string]any
	if code != 0 || json.Unmarshal([]byte(o), &st) != nil || st["pending"] == nil {
		t.Fatalf("status -json: %d %s", code, o)
	}
}

func TestTaskPrintBuildsCommandAndNeverRegisters(t *testing.T) {
	cmd, err := TaskCommand(`E:\bin\foreman.exe`, `MACHINE\svc`, config.DefaultPath, false)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"schtasks /Create", `/TN "Foreman Worker"`, "/SC ONLOGON", `/RU "MACHINE\svc"`, "/RL LIMITED", "-WindowStyle Hidden", `worker run`, `'E:\bin\foreman.exe'`} {
		if !strings.Contains(cmd, want) {
			t.Errorf("task command lacks %q:\n%s", want, cmd)
		}
	}
	if strings.Contains(cmd, "HIGHEST") || strings.Contains(cmd, "/RP") || strings.Contains(cmd, "-config") {
		t.Errorf("task must not elevate, carry a password or an unneeded -config:\n%s", cmd)
	}
	if c2, _ := TaskCommand(`C:\f.exe`, "u", `D:\cfg.json`, true); !strings.Contains(c2, `-config 'D:\cfg.json'`) {
		t.Errorf("custom config missing: %s", c2)
	}
	if _, err := TaskCommand(`W:\it's own dir\f.exe`, "u", "c", false); err == nil {
		t.Error("a quote in the path must be refused")
	}
	cfg, _ := tempConfig(t)
	if code, o, _ := call("worker", "task", "-config", cfg); code == 0 || strings.Contains(o, "schtasks") {
		t.Fatal("worker task without -print must do nothing")
	}
	if code, o, _ := call("worker", "task", "-print", "-config", cfg); code != 0 || !strings.HasPrefix(o, "schtasks /Create") {
		t.Fatalf("worker task -print: %d %q", code, o)
	}
}

func TestExampleConfigHasGlmReviewSlot(t *testing.T) {
	cfg, err := config.Load("config.example.json")
	if err != nil {
		t.Fatal(err)
	}
	l := cfg.SlotLimits()
	if l["glm"]["review"] != 1 || l["desktop"]["gotest"] != 3 || l["buildbox"]["heavy"] != 2 || l["laptop"]["heavy"] != 1 {
		t.Fatalf("slot limits %v", l)
	}
}
