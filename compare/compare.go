// Package compare sends the same recorded events through the Go port and the Rust
// brined-almanac and sets what each made of them side by side. Agreement is the evidence a
// workflow has ported (docs/adrs/0001-port-to-go-alongside-rust.md).
//
// Both sides are driven the way a live `simulate KIND FILE` drives them, with ALMANAC_MODE=live
// and nothing else in the environment: no token and no DATABASE_URL, so every filing goes to a
// LogTracker that prints it, and the store is in memory. The Rust side runs through its binary,
// or a recording of what that printed, and the Go side through Ivy's runtime in this process,
// with the models the binary runs and its LogTracker. What is compared is how the event was
// taken, each run's workflow, result, reason, effects, denied effects and recorded statuses,
// with runs in workflow order, and each filing's tracker key and body as the LogTracker printed
// them. A body carries the event's text, so a difference in one is shown as line numbers and
// hashes.
//
// Two things simulate cannot show come from examples/compare-probe.rs, a second Rust program over
// the same library: the event's run key, and a workflow's scans. A scan case holds what the scans
// read (host reports, or Bugsink's or GitHub's answers) and the time of each. Both sides run them
// in turn against one store, so a rescan, a recovery and the Resolve that closes an earlier filing
// are all compared.
//
// Rust's `why` is not compared, because it is a fixed sentence per ingest, so the ingest
// already carries it: a parse failure is rejected and an event no workflow takes is unrouted.
package compare

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

// Side is what one implementation made of one event.
type Side struct {
	// Ingest is how the event was taken, such as queued or rejected.
	Ingest string `json:"ingest,omitempty"`
	// Key is the event's run key in each workflow that would run it, one "workflow=key" a line.
	// Neither side runs two events with one key at once, and a Resolve closes what was filed
	// under it.
	Key  string `json:"key,omitempty"`
	Runs []Run  `json:"runs,omitempty"`
	// Scans are set for a scan case, which has no event of its own.
	Scans []Scan `json:"scans,omitempty"`
}

// Run is one run the event started, as simulate reports it.
type Run struct {
	Workflow string `json:"workflow"`
	// Result is ran, stopped, failed or budget-tripped.
	Result  string   `json:"result"`
	Effects []Effect `json:"effects,omitempty"`
	// Denied are the kinds of the effects the run was not allowed, such as file, or
	// attest pending.
	Denied []string `json:"denied,omitempty"`
	// Recorded is where each effect is in delivery, such as would-apply.
	Recorded []string `json:"recorded,omitempty"`
	// Reason is why a run stopped, or the error it failed with.
	Reason string `json:"reason,omitempty"`
	// Filed is what the run's filings printed, in the order they were filed.
	Filed []Filed `json:"filed,omitempty"`
	// Resolved is what the run's resolves printed, in the order they were applied.
	Resolved []Resolved `json:"resolved,omitempty"`
}

// Effect is the part of an effect both sides print.
type Effect struct {
	Kind   string `json:"kind"`
	Title  string `json:"title,omitempty"`
	Target string `json:"target,omitempty"`
}

func (e Effect) String() string {
	if e.Title == "" && e.Target == "" {
		return e.Kind
	}
	return fmt.Sprintf("%s %q to %q", e.Kind, e.Title, e.Target)
}

// Case is one recorded event: a payload of a kind. Its kind is the name of the directory it is
// in, so fixtures/host.state.finding/stale.json is a host.state.finding. A case under scan is a
// workflow's scans instead, and its kind is the workflow.
type Case struct {
	// Name is the kind and the file's name without .json, such as host.state.finding/stale.
	Name string `json:"name"`
	Kind string `json:"kind"`
	Path string `json:"-"`
	// Scan is whether the file holds the inputs of scans, not an event.
	Scan bool `json:"scan"`
}

// recordingSuffix ends the file beside a case that holds what the Rust binary printed for it:
// its LogTracker's filings, then simulate's JSON on the last line. It is not .json, so Cases
// never reads a recording as an event. For a scan case it is what examples/compare-probe.rs
// printed.
const recordingSuffix = ".rust.out"

// keySuffix ends the file beside an event that holds its run key as the Rust side builds it.
const keySuffix = ".rust.key"

// Cases are the events under dir, one directory per kind, then the scans under dir/scan, one
// directory per workflow, each in name order.
func Cases(dir string) ([]Case, error) {
	paths, err := filepath.Glob(filepath.Join(dir, "*", "*.json"))
	if err != nil {
		return nil, err
	}
	var out []Case
	for _, path := range paths {
		kind := filepath.Base(filepath.Dir(path))
		out = append(out, Case{Name: kind + "/" + strings.TrimSuffix(filepath.Base(path), ".json"), Kind: kind, Path: path})
	}
	if paths, err = filepath.Glob(filepath.Join(dir, scansDir, "*", "*.json")); err != nil {
		return nil, err
	}
	for _, path := range paths {
		name := filepath.Base(filepath.Dir(path))
		out = append(out, Case{Name: scansDir + "/" + name + "/" + strings.TrimSuffix(filepath.Base(path), ".json"), Kind: name, Path: path, Scan: true})
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no events under %s: compare reads <kind>/<case>.json", dir)
	}
	return out, nil
}

// Recording is where the Rust binary's output for c is kept.
func (c Case) Recording() string {
	return strings.TrimSuffix(c.Path, ".json") + recordingSuffix
}

// KeyRecording is where the run key Rust gives c's event is kept.
func (c Case) KeyRecording() string {
	return strings.TrimSuffix(c.Path, ".json") + keySuffix
}

// Payload is the case's text.
func (c Case) Payload() ([]byte, error) {
	text, err := os.ReadFile(c.Path)
	if err != nil {
		return nil, fmt.Errorf("reading %s: %w", c.Path, err)
	}
	return text, nil
}

// Compared is one case on both sides.
type Compared struct {
	Case string `json:"case"`
	// Differences are what the sides disagree on, one line each. None is agreement.
	Differences []string `json:"differences"`
	Rust        Side     `json:"rust"`
	Go          Side     `json:"go"`
}

// Report is every case compared.
type Report struct {
	Cases []Compared `json:"cases"`
	// Disagreements is how many cases have a difference.
	Disagreements int `json:"disagreements"`
}

// Compare is the case's two sides, and every difference between them. Runs are put in
// workflow order first, since neither side promises the order an event's runs settle in.
func Compare(c Case, rust, golang Side) Compared {
	rust, golang = inWorkflowOrder(rust), inWorkflowOrder(golang)
	return Compared{Case: c.Name, Differences: differences(rust, golang), Rust: rust, Go: golang}
}

func inWorkflowOrder(s Side) Side {
	s.Runs = slices.Clone(s.Runs)
	slices.SortStableFunc(s.Runs, func(a, b Run) int { return strings.Compare(a.Workflow, b.Workflow) })
	return s
}

// Tally is the cases in a report, counting those that disagree.
func Tally(cases []Compared) Report {
	r := Report{Cases: cases}
	for _, c := range cases {
		if len(c.Differences) > 0 {
			r.Disagreements++
		}
	}
	return r
}

func differences(rust, golang Side) []string {
	var out []string
	differ := func(what, r, g string) {
		if r != g {
			out = append(out, fmt.Sprintf("%s: rust %s, go %s", what, shown(r), shown(g)))
		}
	}
	differ("ingest", rust.Ingest, golang.Ingest)
	differ("run key", rust.Key, golang.Key)
	out = append(out, runDifferences(rust.Runs, golang.Runs)...)
	if len(rust.Scans) != len(golang.Scans) {
		return append(out, fmt.Sprintf("scans: rust %d, go %d", len(rust.Scans), len(golang.Scans)))
	}
	for i := range rust.Scans {
		for _, d := range scanDifferences(rust.Scans[i], golang.Scans[i]) {
			out = append(out, fmt.Sprintf("scan %d %s", i+1, d))
		}
	}
	return out
}

func runDifferences(rust, golang []Run) []string {
	if len(rust) != len(golang) {
		return []string{fmt.Sprintf("runs: rust %s, go %s", runsOf(rust), runsOf(golang))}
	}
	var out []string
	differ := func(what, r, g string) {
		if r != g {
			out = append(out, fmt.Sprintf("%s: rust %s, go %s", what, shown(r), shown(g)))
		}
	}
	for i := range rust {
		r, g := rust[i], golang[i]
		at := fmt.Sprintf("run %d ", i+1)
		differ(at+"workflow", r.Workflow, g.Workflow)
		differ(at+"result", r.Result, g.Result)
		differ(at+"reason", r.Reason, g.Reason)
		differ(at+"denied", strings.Join(r.Denied, ", "), strings.Join(g.Denied, ", "))
		differ(at+"recorded", strings.Join(r.Recorded, ", "), strings.Join(g.Recorded, ", "))
		if !slices.Equal(r.Effects, g.Effects) {
			out = append(out, fmt.Sprintf("%seffects: rust %s, go %s", at, effectsOf(r.Effects), effectsOf(g.Effects)))
		}
		if !slices.Equal(r.Resolved, g.Resolved) {
			out = append(out, fmt.Sprintf("%sresolved: rust %s, go %s", at, resolvedOf(r.Resolved), resolvedOf(g.Resolved)))
		}
		if len(r.Filed) != len(g.Filed) {
			out = append(out, fmt.Sprintf("%sfiled: rust %d, go %d", at, len(r.Filed), len(g.Filed)))
			continue
		}
		for j := range r.Filed {
			rf, gf := r.Filed[j], g.Filed[j]
			filing := fmt.Sprintf("%sfiling %d ", at, j+1)
			differ(filing+"key", rf.Key, gf.Key)
			if !slices.Equal(rf.Body, gf.Body) {
				out = append(out, filing+"body: "+bodyDifference(rf.Body, gf.Body))
			}
		}
	}
	return out
}

func shown(s string) string {
	if s == "" {
		return "(none)"
	}
	return fmt.Sprintf("%q", s)
}

func effectsOf(effects []Effect) string {
	if len(effects) == 0 {
		return "(none)"
	}
	parts := make([]string, len(effects))
	for i, e := range effects {
		parts[i] = e.String()
	}
	return "[" + strings.Join(parts, "; ") + "]"
}

// Render is the report for a person: each case's verdict, its differences, and a total.
func Render(r Report) string {
	var b strings.Builder
	for _, c := range r.Cases {
		if len(c.Differences) == 0 {
			fmt.Fprintf(&b, "agree     %s: %s\n", c.Case, summary(c.Go))
			continue
		}
		fmt.Fprintf(&b, "DISAGREE  %s\n", c.Case)
		for _, d := range c.Differences {
			fmt.Fprintf(&b, "          %s\n", d)
		}
	}
	fmt.Fprintf(&b, "%d of %d case(s) disagree", r.Disagreements, len(r.Cases))
	return b.String()
}

func summary(s Side) string {
	if len(s.Scans) > 0 {
		return scansSummary(s.Scans)
	}
	if len(s.Runs) == 0 {
		return s.Ingest
	}
	return s.Ingest + ", " + runsOf(s.Runs)
}

func runsOf(runs []Run) string {
	if len(runs) == 0 {
		return "(no run)"
	}
	parts := make([]string, len(runs))
	for i, run := range runs {
		parts[i] = fmt.Sprintf("%q %s", run.Workflow, run.Result)
		if run.Reason != "" {
			parts[i] += fmt.Sprintf(" (%q)", run.Reason)
		}
		if len(run.Effects) > 0 {
			parts[i] += " " + effectsOf(run.Effects)
		}
	}
	return strings.Join(parts, "; ")
}
