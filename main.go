// Command foreman is one program with subcommands: a job bookkeeping tool for
// landing finished branches, review dispatch, finding-to-proof and search.
// Each subcommand lives in its own cmd_<name>.go and registers itself in
// init(), so later steps add files without editing this one.
package main

import (
	"fmt"
	"io"
	"os"
	"sort"
)

// Command is one subcommand. Run receives the arguments after its name and
// returns the process exit code.
type Command struct {
	Name    string
	Summary string
	Run     func(args []string, stdout, stderr io.Writer) int
}

var registry = map[string]Command{}

// Register adds a subcommand. It panics on a duplicate name, which is a
// programming error caught at start-up.
func Register(c Command) {
	if c.Name == "" || c.Run == nil {
		panic("foreman: command needs a name and a Run function")
	}
	if _, dup := registry[c.Name]; dup {
		panic("foreman: duplicate command " + c.Name)
	}
	registry[c.Name] = c
}

func usage(w io.Writer) {
	fmt.Fprintln(w, "usage: foreman <command> [args]")
	names := make([]string, 0, len(registry))
	for n := range registry {
		names = append(names, n)
	}
	sort.Strings(names)
	for _, n := range names {
		fmt.Fprintf(w, "  %-10s %s\n", n, registry[n].Summary)
	}
}

func run(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		usage(stdout)
		if len(args) == 0 {
			return 2
		}
		return 0
	}
	c, ok := registry[args[0]]
	if !ok {
		fmt.Fprintf(stderr, "foreman: unknown command %q\n", args[0])
		usage(stderr)
		return 2
	}
	return c.Run(args[1:], stdout, stderr)
}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}
