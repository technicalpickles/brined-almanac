// Command check-mill-gates fails if any mill workflow under a directory has a key named `auto`, or
// doesn't end in a gate. scripts/check-mill-gates is the way to run it, and says why.
package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	// The library and version mill's own loader decodes with, so a key means here what it means
	// to mill.
	"gopkg.in/yaml.v3"
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: check-mill-gates DIR")
		os.Exit(2)
	}
	found, problems := check(os.Args[1])
	for _, p := range problems {
		fmt.Fprintln(os.Stderr, p)
	}
	if len(problems) > 0 {
		fmt.Fprintln(os.Stderr, "check-mill-gates: failed; a person decides every mill gate, so none may have an auto policy, and every workflow ends in one")
		os.Exit(1)
	}
	fmt.Printf("check-mill-gates: %d workflow(s), each ends in a gate, no auto key\n", found)
}

// check reads every workflow.yaml under root. Anything it can't read in full is a problem, not a
// pass.
func check(root string) (found int, problems []string) {
	dir, err := filepath.EvalSymlinks(root)
	if err != nil {
		return 0, []string{err.Error()}
	}
	err = filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		switch {
		case err != nil:
			return err
		case d.Type()&fs.ModeSymlink != 0:
			// mill follows links and this walk doesn't, so a link could hide a workflow.
			problems = append(problems, path+": a symlink, which this check does not follow; use a real file")
		case d.IsDir() || !strings.EqualFold(d.Name(), "workflow.yaml"):
		default:
			found++
			problems = append(problems, fileProblems(path)...)
		}
		return nil
	})
	if err != nil {
		problems = append(problems, err.Error())
	}
	if found == 0 {
		problems = append(problems, "no workflow.yaml under "+root)
	}
	return found, problems
}

// fileProblems is one problem for each `auto` key in the file, however YAML spells it, and one if its
// first document, the one mill loads, doesn't end in a gate that closes on a person's answer.
func fileProblems(path string) (problems []string) {
	content, err := os.ReadFile(path)
	if err != nil {
		return []string{err.Error()}
	}
	for dec, first := yaml.NewDecoder(bytes.NewReader(content)), true; ; first = false {
		var doc yaml.Node
		switch err := dec.Decode(&doc); {
		case errors.Is(err, io.EOF):
			return problems
		case err != nil:
			return append(problems, fmt.Sprintf("%s: %v", path, err))
		}
		if first {
			problems = append(problems, lastStep(path, &doc)...)
		}
		for _, line := range autoLines(&doc) {
			problems = append(problems, fmt.Sprintf("%s:%d: an auto key", path, line))
		}
	}
}

// lastStep is a problem unless the workflow's last step is a gate whose evidence is the answer. With
// `status` evidence mill merges the pull request itself once the gate is approved.
func lastStep(path string, doc *yaml.Node) []string {
	var workflow struct {
		Steps []struct{ Name, Kind, Evidence string }
	}
	if err := doc.Decode(&workflow); err != nil {
		return []string{fmt.Sprintf("%s: %v", path, err)}
	}
	if len(workflow.Steps) == 0 {
		return []string{path + ": no steps, so no gate"}
	}
	last := workflow.Steps[len(workflow.Steps)-1]
	if last.Kind != "gate" || last.Evidence != "gate" {
		return []string{fmt.Sprintf("%s: the last step, %q, is not a gate with evidence: gate", path, last.Name)}
	}
	return nil
}

// autoLines doesn't follow aliases: what one points at is in the same document and is visited there.
func autoLines(n *yaml.Node) (lines []int) {
	if n.Kind == yaml.MappingNode {
		for i := 0; i < len(n.Content); i += 2 {
			// Decode resolves escapes, tags and an aliased key. A key that isn't a string fails it.
			var key string
			if n.Content[i].Decode(&key) == nil && key == "auto" {
				lines = append(lines, n.Content[i].Line)
			}
		}
	}
	for _, child := range n.Content {
		lines = append(lines, autoLines(child)...)
	}
	return lines
}
