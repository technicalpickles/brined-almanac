package securityalerts_test

import (
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/runtime"
	"github.com/ivy/almanac/skift"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/brine/securityalerts"
	"github.com/technicalpickles/brined-almanac/internal/skiftgraph"
	"github.com/technicalpickles/brined-almanac/routing"
)

// overSkift is a runtime that reads open nodes from graph and files to it with upstream's
// tracker, as the binary does with SKIFT_ADDRESS set.
func overSkift(t *testing.T, graph *skiftgraph.Graph, mode effect.Mode) *runtime.Runtime {
	t.Helper()
	server := httptest.NewServer(graph)
	t.Cleanup(server.Close)
	w, err := securityalerts.New()
	if err != nil {
		t.Fatal(err)
	}
	set := providersFor(t, api(t), true)
	providers.Provide(set, brine.OpenNodes{Client: skift.NewClient(server.URL)})
	tasks := routing.ProjectTargets{Tracker: skift.NewTracker(server.URL)}
	providers.Provide[effect.Tracker](set, routing.Router{Issues: &tracker{t: t}, Tasks: tasks})
	rt := runtime.New([]workflow.Registered{w}, set, runtime.InMode(mode))
	if err := rt.Validate(); err != nil {
		t.Fatal(err)
	}
	return rt
}

// The title the model files is the only thing that marks a task as open, so the reader has to
// take back exactly what the workflow wrote.
func TestAScanFindsNothingWhileTheNodesItFiledAreOpen(t *testing.T) {
	graph := &skiftgraph.Graph{}
	rt := overSkift(t, graph, effect.Live)
	if first := backfill(t, rt); first.Queued != 2 {
		t.Fatalf("%+v", first)
	}
	settle(t, rt)
	if nodes := graph.Nodes(); len(nodes) != 2 {
		t.Fatalf("%+v", nodes)
	}
	if again := backfill(t, rt); again.Found != 0 {
		t.Errorf("%+v", again)
	}
}

func TestADeliveryIDCarriesTheScansDay(t *testing.T) {
	graph := &skiftgraph.Graph{}
	rt := overSkift(t, graph, effect.Live)
	before := time.Now().UTC().Format(time.DateOnly)
	backfill(t, rt)
	settle(t, rt)
	graph.Close("done")
	again := backfill(t, rt)
	if before != time.Now().UTC().Format(time.DateOnly) {
		t.Skip("the UTC day changed during the test")
	}
	// Closed the same day with the alerts still there: both findings come back under ids the
	// store has seen.
	if again.Found != 2 || again.Unchanged != 2 {
		t.Errorf("%+v", again)
	}
}

func TestADryRunReadsSkiftAndWritesNothingToIt(t *testing.T) {
	graph := &skiftgraph.Graph{}
	rt := overSkift(t, graph, effect.DryRun)
	if first := backfill(t, rt); first.Queued != 2 {
		t.Fatalf("%+v", first)
	}
	settle(t, rt)
	calls := graph.Calls()
	if len(calls) == 0 {
		t.Fatal("skift was never asked")
	}
	for _, c := range calls {
		if !strings.HasPrefix(c.Method, "List") {
			t.Errorf("a dry run called %s", c.Method)
		}
	}
}
