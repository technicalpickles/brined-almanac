// Package hoststate files a task for each host check that has been failing long enough, and one
// when a host's report stops arriving, and closes them once the outage is over. It is the Go port
// of src/workflows/host_state.rs; the rules for what is due live in the top-level hoststate
// package.
package hoststate

import (
	"github.com/ivy/almanac/engine"
	"github.com/ivy/almanac/hostile"

	. "github.com/ivy/almanac/dsl"

	"github.com/technicalpickles/brined-almanac/brine"
)

// Model is the workflow, as data the engine runs and the checker proves.
var Model = Define("host-state",
	Intent("File one task for each host check that has been failing long enough, and one when a host's report stops arriving. Close a check's tasks once it has been ok for an hour, and a host's stale tasks once its reports have been current for an hour."),
	On(brine.HostStateFinding),
	Key(outage),
	May(Files, Resolves),
	Limits(PerHour(1000)),
	Scan(brine.ScanHostState),

	Observe("filing", "Find the project and the start", filing, brine.FileFinding, finding),
	Decide("file", "What does the task say, or which tasks are done?",
		Rule("check", "A check failing long enough", finding.Is(brine.IsCheck),
			File(target, Title("host-state: %s %s on %s since %s %s"), check, status, host, sinceDate, sinceTime).
				With(ShowingText(body))),
		Rule("recovered", "A check back to ok", finding.Is(brine.IsRecovered),
			Resolve(target, Filed(outage), Title("host-state: %s ok on %s since %s %s"), check, host, sinceDate, sinceTime)),
		Rule("resumed", "Reports arriving again", finding.Is(brine.IsResumed),
			Resolve(target, Filed(outage), Title("host-state: reports from %s current since %s %s"), host, sinceDate, sinceTime)),
		Rule("stale_since", "No report since a known time", finding.Is(brine.HasSince),
			File(target, Title("host-state: no report from %s since %s %s"), host, sinceDate, sinceTime).
				With(ShowingText(body))),
		Otherwise("stale", "No report at all",
			File(target, Title("host-state: no report from %s"), host).
				With(ShowingText(body))),
	),
)

// The facts a run reads. The event is clean but its body, which the host wrote.
var (
	finding = EventOf(brine.HostStateFinding)
	outage  = Field[hostile.Slug](finding, "outage")
	host    = Field[hostile.Slug](finding, "host")
	check   = Field[*hostile.Slug](finding, "check")
	status  = Field[*hostile.Slug](finding, "status")
	body    = HostileField[string](finding, "body")

	filing    = Fact[brine.Filing]("filing")
	target    = Field[hostile.Slug](filing, "target")
	since     = Field[*brine.Since](filing, "since")
	sinceDate = Field[hostile.Slug](since, "date")
	sinceTime = Field[hostile.Slug](since, "time")
)

// New is the workflow, ready for a runtime to run.
func New() (*engine.Workflow, error) {
	return engine.New(brine.Vocabulary, Model)
}
