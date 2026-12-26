package securityalerts_test

import (
	"context"
	"errors"
	"net/http/httptest"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ivy/almanac/skift"

	"github.com/technicalpickles/brined-almanac/internal/skiftgraph"
	"github.com/technicalpickles/brined-almanac/securityalerts"
)

var (
	morning  = time.Date(2026, 11, 10, 9, 0, 0, 0, time.UTC)
	evening  = time.Date(2026, 11, 10, 15, 0, 0, 0, time.UTC)
	tomorrow = time.Date(2026, 11, 11, 9, 0, 0, 0, time.UTC)
)

func serveGraph(t *testing.T, graph *skiftgraph.Graph) *skift.Client {
	t.Helper()
	server := httptest.NewServer(graph)
	t.Cleanup(server.Close)
	return skift.NewClient(server.URL)
}

// overdueRead is a repository with one overdue secret and both sources on.
func overdueRead(number int) securityalerts.RepoRead {
	return securityalerts.RepoRead{
		Dependabot: securityalerts.Coverage{On: true},
		Secrets: securityalerts.Coverage{On: true, Alerts: []securityalerts.Alert{
			securityalerts.Secret{ID: uint64(number), Kind: "token", Created: securityalerts.DayOf(morning.AddDate(0, 0, -3)), URL: "https://example.test/1"},
		}},
	}
}

// uncovered is a repository with nothing overdue and Dependabot alerts off.
func uncovered() securityalerts.RepoRead {
	return securityalerts.RepoRead{Secrets: securityalerts.Coverage{On: true}}
}

func tickOf(repos ...string) securityalerts.Tick {
	var results []securityalerts.Result
	for i, repo := range repos {
		read := overdueRead(i + 1)
		if repo == "example/off" {
			read = uncovered()
		}
		results = append(results, securityalerts.Result{Repo: repo, Read: read})
	}
	return securityalerts.NewTick(results)
}

// asked is the delivery ids a tick files at now after asking skift.
func asked(t *testing.T, client *skift.Client, now time.Time, repos ...string) []string {
	t.Helper()
	tick := tickOf(repos...)
	tick.SkipFiled(context.Background(), client, securityalerts.DayOf(now))
	return ids(t, tick, now)
}

// ids is the delivery ids, each with its digest cut out so a test reads as what files.
func ids(t *testing.T, tick securityalerts.Tick, now time.Time) []string {
	t.Helper()
	findings, err := tick.Findings(securityalerts.DayOf(now))
	if err != nil {
		t.Fatal(err)
	}
	out := []string{}
	for _, f := range findings {
		before, after, _ := strings.Cut(f.DeliveryID, "@")
		_, day, dated := strings.Cut(after, "~")
		if dated {
			before += "~" + day
		}
		out = append(out, strings.TrimPrefix(before, "scan:security-alerts/"))
	}
	return out
}

func want(t *testing.T, got []string, expected ...string) {
	t.Helper()
	if expected == nil {
		expected = []string{}
	}
	if !slices.Equal(got, expected) {
		t.Errorf("files %q, want %q", got, expected)
	}
}

func TestAnOpenNodeHoldsItsRepositoryUnderAnyCount(t *testing.T) {
	graph := &skiftgraph.Graph{}
	graph.Add("one", "security-alerts: 9 overdue on example/one (9 high)", "open", "almanac")
	graph.Add("brined-almanac", "security-alerts: alerts are off on 4 repositories", "open", "almanac")
	client := serveGraph(t, graph)

	want(t, asked(t, client, morning, "example/one", "example/two", "example/off"), "example/two~2026-11-10")
}

func TestOnlyAnOpenAlmanacNodeWithThisRepositorysTitleHolds(t *testing.T) {
	graph := &skiftgraph.Graph{}
	graph.Add("one", "security-alerts: 1 overdue on other/one (1 secret)", "open", "almanac")
	graph.Add("one", "security-alerts: 1 overdue on example/one (1 secret)", "done", "almanac")
	graph.Add("one", "security-alerts: 1 overdue on example/one (1 secret)", "dropped", "almanac")
	graph.Add("one", "security-alerts: 1 overdue on example/one (1 secret)", "open")
	graph.Add("one", "fix: security-alerts: 1 overdue on example/one (1 secret)", "open", "almanac")
	graph.Add("one", "security-alerts: some overdue on example/one (1 secret)", "open", "almanac")
	graph.Add("one", "security-alerts: 1 overdue on example/one", "open", "almanac")
	graph.Add("brined-almanac", "security-alerts: alerts are off on 2 repository", "open", "almanac")
	client := serveGraph(t, graph)

	want(t, asked(t, client, morning, "example/one", "example/off"), "example/one~2026-11-10", "coverage~2026-11-10")
}

func TestACoverageNodeForOneRepositoryHolds(t *testing.T) {
	graph := &skiftgraph.Graph{}
	graph.Add("brined-almanac", "security-alerts: alerts are off on 1 repository", "open", "almanac")

	want(t, asked(t, serveGraph(t, graph), morning, "example/off"))
}

func TestTheListingAsksForTheOpenAlmanacNodesOfTheProject(t *testing.T) {
	graph := &skiftgraph.Graph{}
	asked(t, serveGraph(t, graph), morning, "example/one")

	calls := graph.Calls()
	if len(calls) != 1 || calls[0].Method != "ListNodes" {
		t.Fatalf("got %v", calls)
	}
	filter := map[string]any{"projects": []any{"one"}, "labels": []any{"almanac"}, "status": "STATUS_OPEN"}
	if !reflect.DeepEqual(calls[0].Request["filter"], filter) || calls[0].Request["view"] != "VIEW_SUMMARY" {
		t.Errorf("got %v", calls[0].Request)
	}
}

func TestAnOpenNodeOnALaterPageHolds(t *testing.T) {
	graph := &skiftgraph.Graph{PageSize: 1}
	graph.Add("one", "something else", "open", "almanac")
	graph.Add("one", "security-alerts: 1 overdue on example/one (1 secret)", "open", "almanac")

	want(t, asked(t, serveGraph(t, graph), morning, "example/one"))
}

func TestAClosedNodeFilesAgainOnALaterDayAndNotTwiceOnOne(t *testing.T) {
	for _, status := range []string{"done", "dropped"} {
		graph := &skiftgraph.Graph{}
		client := serveGraph(t, graph)
		delivery := func(now time.Time) string {
			tick := tickOf("example/one")
			tick.SkipFiled(context.Background(), client, securityalerts.DayOf(now))
			findings, err := tick.Findings(securityalerts.DayOf(now))
			if err != nil || len(findings) != 1 {
				t.Fatal(findings, err)
			}
			return findings[0].DeliveryID
		}
		first := delivery(morning)
		graph.Add("one", "security-alerts: 1 overdue on example/one (1 secret)", status, "almanac")

		// The store drops a delivery id it has seen, so the same id is what files nothing.
		if same := delivery(evening); same != first {
			t.Errorf("%s: %s then %s on one day", status, first, same)
		}
		next := delivery(tomorrow)
		if expected := strings.TrimSuffix(first, "~2026-11-10") + "~2026-11-11"; next != expected || next == first {
			t.Errorf("%s: %s then %s the next day", status, first, next)
		}
	}
}

func TestAProjectSkiftHasNeverHeardOfFiles(t *testing.T) {
	graph := &skiftgraph.Graph{Strict: true}

	want(t, asked(t, serveGraph(t, graph), morning, "example/one", "example/off"), "example/one~2026-11-10", "coverage~2026-11-10")
}

func TestAnArchivedProjectHoldsOnlyItsOwnFindingAndSaysSo(t *testing.T) {
	graph := &skiftgraph.Graph{}
	graph.Archive("one")
	client := serveGraph(t, graph)
	tick := tickOf("example/one", "example/two", "example/off")
	tick.SkipFiled(context.Background(), client, securityalerts.DayOf(morning))

	want(t, ids(t, tick, morning), "example/two~2026-11-10", "coverage~2026-11-10")
	want(t, tick.Archived, "example/one has overdue alerts, but its skift project one is archived")
	if len(tick.Failed) != 0 {
		t.Error(tick.Failed)
	}
}

func TestAnArchivedCoverageProjectHoldsTheCoverageFinding(t *testing.T) {
	graph := &skiftgraph.Graph{}
	graph.Archive("brined-almanac")
	tick := tickOf("example/off")
	tick.SkipFiled(context.Background(), serveGraph(t, graph), securityalerts.DayOf(morning))

	want(t, ids(t, tick, morning))
	want(t, tick.Archived, "alerts are off somewhere, but the skift project brined-almanac is archived")
}

func TestARepositoryWhoseNodesCannotBeReadFilesNothingAndHoldsCoverage(t *testing.T) {
	graph := &skiftgraph.Graph{}
	graph.Break("one")
	tick := tickOf("example/one", "example/two", "example/off")
	tick.SkipFiled(context.Background(), serveGraph(t, graph), securityalerts.DayOf(morning))

	want(t, ids(t, tick, morning), "example/two~2026-11-10")
	if len(tick.Failed) != 1 || !strings.HasPrefix(tick.Failed[0].Error(), "example/one: ") {
		t.Fatal(tick.Failed)
	}
	var refusal *skift.Refusal
	if !errors.As(tick.Failed[0], &refusal) || refusal.Code != "unavailable" {
		t.Error(tick.Failed[0])
	}
}

func TestAFailedCoverageListingHoldsOnlyTheCoverageFinding(t *testing.T) {
	graph := &skiftgraph.Graph{}
	graph.Break("brined-almanac")
	tick := tickOf("example/one", "example/off")
	tick.SkipFiled(context.Background(), serveGraph(t, graph), securityalerts.DayOf(morning))

	want(t, ids(t, tick, morning), "example/one~2026-11-10")
	if len(tick.Failed) != 1 || !strings.HasPrefix(tick.Failed[0].Error(), "coverage: ") {
		t.Error(tick.Failed)
	}
}

func TestSkiftDownForEveryRepositoryFailsTheScan(t *testing.T) {
	server := httptest.NewServer(&skiftgraph.Graph{})
	address := server.URL
	server.Close()
	tick := tickOf("example/one", "example/two")
	tick.SkipFiled(context.Background(), skift.NewClient(address), securityalerts.DayOf(morning))

	_, err := tick.Findings(securityalerts.DayOf(morning))
	if err == nil || !strings.Contains(err.Error(), "example/one: ") || !strings.Contains(err.Error(), "example/two: ") {
		t.Fatal(err)
	}
}

func TestOnlyWhatWouldFileIsAskedAbout(t *testing.T) {
	graph := &skiftgraph.Graph{}
	quiet := securityalerts.RepoRead{Dependabot: securityalerts.Coverage{On: true}, Secrets: securityalerts.Coverage{On: true}}
	tick := securityalerts.NewTick([]securityalerts.Result{{Repo: "example/quiet", Read: quiet}})
	tick.SkipFiled(context.Background(), serveGraph(t, graph), securityalerts.DayOf(morning))

	if calls := graph.Calls(); len(calls) != 0 {
		t.Error(calls)
	}
}

func TestWithoutSkiftTheIdsCarryNoDay(t *testing.T) {
	want(t, ids(t, tickOf("example/one", "example/off"), morning), "example/one", "coverage")
}
