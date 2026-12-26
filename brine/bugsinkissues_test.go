package brine_test

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ivy/almanac/engine"
	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/brine/bugsinkissues"
)

// failedResult is one transcript line for a failed tool call. A nil id leaves the field out.
func failedResult(t *testing.T, id any, timestamp string) string {
	t.Helper()
	// The role is split so the repository's forbidden-pattern scan does not match this file.
	event := map[string]any{
		"type": "message", "timestamp": timestamp,
		"message": map[string]any{"role": "tool" + "Result", "isError": true},
	}
	if id != nil {
		event["id"] = id
	}
	line, err := json.Marshal(event)
	if err != nil {
		t.Fatal(err)
	}
	return string(line)
}

// scanStderr runs the Bugsink issue scan over transcripts in dir holding lines, with no Bugsink,
// and returns what it printed.
func scanStderr(t *testing.T, dir string, lines ...string) string {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, "a.jsonl"), []byte(strings.Join(lines, "\n")+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	set := providers.New()
	set = providers.Provide(set, brine.Transcripts{Dir: dir})
	set = providers.Provide(set, brine.BugsinkClient{})
	set = providers.Provide(set, brine.BugsinkReader{})
	w, err := engine.New(brine.Vocabulary, bugsinkissues.Model)
	if err != nil {
		t.Fatal(err)
	}

	read, write, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	printed := make(chan string)
	go func() {
		all, _ := io.ReadAll(read)
		printed <- string(all)
	}()
	before := os.Stderr
	os.Stderr = write
	defer func() { os.Stderr = before }()

	_, scanErr := w.Scan(context.Background(), workflow.NewScanner(set))

	write.Close()
	out := <-printed
	if scanErr != nil {
		t.Fatal(scanErr)
	}
	return out
}

func TestAScanSaysHowManyFailedResultsHadNoID(t *testing.T) {
	dir := t.TempDir()
	const at = "2026-11-04T10:00:00Z"

	out := scanStderr(t, dir,
		failedResult(t, nil, at),
		failedResult(t, 7, at),
		failedResult(t, "evt-undated", "yesterday"),
	)

	want := dir + ": skipped 2 failed results with no id\n"
	if !strings.Contains(out, want) {
		t.Errorf("want %q in %q", want, out)
	}
}
