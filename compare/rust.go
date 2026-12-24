package compare

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Rust is the Rust side of a comparison: the binary to run, or, with none, the recordings
// beside each case.
type Rust struct {
	// Binary is the Rust brined-almanac to run on each case. Empty reads the recordings. The
	// probe cargo builds beside it, examples/compare-probe, gives the run keys and the scans.
	Binary string
	// Record writes what Binary printed beside each case, for later comparisons to read.
	Record bool
}

// Sides is what the Rust side made of each case. Recording writes nothing until every case has
// run and none is refused, so a refusal leaves every recording as it was.
func (r Rust) Sides(ctx context.Context, cases []Case) ([]Side, error) {
	sides := make([]Side, len(cases))
	recordings := map[string][]byte{}
	for i, c := range cases {
		text, err := r.output(ctx, c)
		if err != nil {
			return nil, err
		}
		recordings[c.Recording()] = text
		if c.Scan {
			if sides[i], err = parseScans(text); err != nil {
				return nil, fmt.Errorf("%s: %w", c.Name, err)
			}
			continue
		}
		if sides[i], err = parseSimulate(text); err != nil {
			return nil, err
		}
		key, err := r.key(ctx, c)
		if err != nil {
			return nil, err
		}
		recordings[c.KeyRecording()] = key
		sides[i].Key = strings.TrimSuffix(string(key), "\n")
	}
	if !r.Record {
		return sides, nil
	}
	for i, c := range cases {
		if err := refuseUnrouting(c, sides[i]); err != nil {
			return nil, err
		}
	}
	for path, text := range recordings {
		if err := os.WriteFile(path, text, 0o644); err != nil {
			return nil, fmt.Errorf("recording %s: %w", path, err)
		}
	}
	return sides, nil
}

// output is what the binary prints for c, or with no binary, its recording.
func (r Rust) output(ctx context.Context, c Case) ([]byte, error) {
	switch {
	case r.Binary == "":
		return recording(c, c.Recording())
	case c.Scan:
		return r.run(ctx, c, r.probe(), "scan", c.Kind, c.Path)
	default:
		return r.run(ctx, c, r.Binary, "--format", "json", "simulate", c.Kind, c.Path)
	}
}

// key is the run key the probe prints for c, or with no binary, its recording.
func (r Rust) key(ctx context.Context, c Case) ([]byte, error) {
	if r.Binary == "" {
		return recording(c, c.KeyRecording())
	}
	return r.run(ctx, c, r.probe(), "key", c.Kind, c.Path)
}

func recording(c Case, path string) ([]byte, error) {
	text, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("no recording of the Rust binary for %s (run compare --rust BIN --record): %w", c.Name, err)
	}
	return text, nil
}

// probe is where cargo puts examples/compare-probe.rs, beside the binary.
func (r Rust) probe() string {
	return filepath.Join(filepath.Dir(r.Binary), "examples", "compare-probe")
}

// unrouted is the ingest of an event no workflow takes.
const unrouted = "unrouted"

// refuseUnrouting stops a recording that a binary without c's workflow would make: one that
// turns a case the old recording routed into unrouted. That is a stale or wrong binary far more
// often than a change to Rust, and recording it would make the comparison agree on nothing.
func refuseUnrouting(c Case, now Side) error {
	if c.Scan || now.Ingest != unrouted {
		return nil
	}
	text, err := os.ReadFile(c.Recording())
	if err != nil {
		return nil
	}
	was, err := parseSimulate(text)
	if err != nil || was.Ingest == unrouted {
		return nil
	}
	return fmt.Errorf("not recording %s: the Rust binary leaves it unrouted, but its recording has it %s, "+
		"so the binary is likely stale or not brined-almanac; build it from main, or delete %s to record anyway",
		c.Name, was.Ingest, c.Recording())
}

// run runs a Rust program live on c, with nothing in its environment but PATH and
// ALMANAC_MODE=live. With no token and no DATABASE_URL, the binary files through its
// LogTracker into an in-memory store, so it reaches nothing, reads only the shared config files,
// and prints each body it would file.
func (r Rust) run(ctx context.Context, c Case, program string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, program, args...)
	cmd.Env = []string{"PATH=" + os.Getenv("PATH"), "ALMANAC_MODE=live"}
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return nil, fmt.Errorf("compare needs the Rust binary and its probe, from cargo build --bins --examples: %w", err)
		}
		return nil, fmt.Errorf("the Rust binary failed on %s: %w: %s", c.Name, err, strings.TrimSpace(stderr.String()))
	}
	return stdout.Bytes(), nil
}

// simulated is what the Rust `--format json simulate` prints on its last line: the ingest as its
// {:?}, and each outcome as its {:?}, followed for a run by " recorded as [Status, ...]".
type simulated struct {
	Simulate string   `json:"simulate"`
	Outcomes []string `json:"outcomes"`
}

// parseSimulate reads what the Rust binary printed: its LogTracker's filings, then simulate's
// JSON on the last line.
func parseSimulate(text []byte) (Side, error) {
	printed, last := "", strings.TrimSuffix(string(text), "\n")
	if at := strings.LastIndexByte(last, '\n'); at >= 0 {
		printed, last = last[:at+1], last[at+1:]
	}
	var s simulated
	if err := json.Unmarshal([]byte(last), &s); err != nil {
		return Side{}, fmt.Errorf("the Rust output does not end in simulate's JSON: %w", err)
	}
	runs, err := parseRuns(printed, s.Outcomes)
	return Side{Ingest: kebab(s.Simulate), Runs: runs}, err
}

// parseRuns is the runs the outcome lines describe, each with what the LogTracker printed for it.
func parseRuns(printed string, outcomes []string) ([]Run, error) {
	runs := []Run{}
	var runIDs []string
	for _, line := range outcomes {
		run, id, err := parseOutcome(line)
		if err != nil {
			return nil, err
		}
		runs = append(runs, run)
		runIDs = append(runIDs, id)
	}
	filings, err := parseFilings(printed)
	if err != nil {
		return nil, fmt.Errorf("the Rust binary %w", err)
	}
	if err := fileUnder(runs, runIDs, filings); err != nil {
		return nil, fmt.Errorf("the Rust binary %w", err)
	}
	return runs, nil
}

// parseOutcome is the run an outcome line describes, and its run id, empty for an outcome with
// no run.
func parseOutcome(line string) (Run, string, error) {
	outcome, rest, err := parseDebug(line)
	if err != nil {
		return Run{}, "", err
	}
	runID := outcome.fields["run_id"].str()
	run := Run{Result: kebab(outcome.name), Workflow: outcome.fields["workflow"].str()}
	switch outcome.name {
	case "Stopped":
		run.Reason = outcome.fields["reason"].str()
	case "Failed":
		run.Reason = outcome.fields["error"].str()
	case "BudgetTripped":
		if w := outcome.fields["workflow"]; w.name == "Some" {
			run.Workflow = w.str()
		} else {
			run.Workflow = ""
		}
	}
	for _, e := range outcome.fields["effects"].items {
		run.Effects = append(run.Effects, Effect{Kind: kebab(e.name), Title: titleOf(e), Target: e.fields["target"].str()})
	}
	for _, d := range outcome.fields["denied"].items {
		run.Denied = append(run.Denied, denied(kebab(d.fields["kind"].str()), kebab(d.fields["attests"].str())))
	}
	if statuses, ok := strings.CutPrefix(strings.TrimSpace(rest), "recorded as "); ok {
		list, _, err := parseDebug(statuses)
		if err != nil {
			return Run{}, "", err
		}
		for _, status := range list.items {
			run.Recorded = append(run.Recorded, kebab(status.name))
		}
	}
	return run, runID, nil
}

// denied is a denied effect as both sides can say it: its kind, and an Attest's state. Rust
// writes no state as None, and Go as an empty one.
func denied(kind, attests string) string {
	if attests == "" || attests == "none" {
		return kind
	}
	return kind + " " + attests
}

// titleOf is a File's title, an Ask's question, or a Resolve's evidence.
func titleOf(e debug) string {
	if title, ok := e.fields["title"]; ok {
		return title.str()
	}
	if evidence, ok := e.fields["evidence"]; ok {
		return evidence.str()
	}
	return e.fields["question"].str()
}
