package hoststate_test

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ivy/almanac/check"
	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/engine"
	"github.com/ivy/almanac/hostile"
	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/brine/hoststate"
	rules "github.com/technicalpickles/brined-almanac/hoststate"
	"github.com/technicalpickles/brined-almanac/internal/walktest"
)

var now = time.Date(2026, 11, 10, 15, 0, 0, 0, time.UTC)

func critical(t *testing.T) string {
	t.Helper()
	data, err := os.ReadFile("../../tests/fixtures/host_state/mac.json")
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func hosts(t *testing.T) rules.Hosts {
	t.Helper()
	h, err := rules.ParseHosts("[[host]]\nname = \"mac\"\nproject = \"brined-almanac\"\n")
	if err != nil {
		t.Fatal(err)
	}
	return h
}

// scanned is the one payload a scan of files finds.
func scanned(t *testing.T, files map[string]string) json.RawMessage {
	t.Helper()
	dir := t.TempDir()
	for name, text := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	previous := now.Add(-15 * time.Minute)
	found := brine.ScanFindings(hosts(t), dir, now, &previous, &rules.Episodes{})
	if len(found) != 1 {
		t.Fatalf("want one finding, got %+v", found)
	}
	return found[0].Payload
}

// withoutSince is payload as a stale event filed before missing reports had a since.
func withoutSince(t *testing.T, payload json.RawMessage) json.RawMessage {
	t.Helper()
	var fields map[string]any
	if err := json.Unmarshal(payload, &fields); err != nil {
		t.Fatal(err)
	}
	fields["since"] = nil
	out, err := json.Marshal(fields)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func walk(t *testing.T, payload json.RawMessage) (engine.Ended, effect.File) {
	t.Helper()
	w, err := hoststate.New()
	if err != nil {
		t.Fatal(err)
	}
	ended, err := w.Walk(context.Background(), walktest.Cx{}, payload)
	if err != nil {
		t.Fatal(err)
	}
	if len(ended.Decided.Effects) != 1 {
		t.Fatalf("want one effect, got %+v", ended.Decided.Effects)
	}
	file, ok := ended.Decided.Effects[0].(effect.File)
	if !ok {
		t.Fatalf("want a File, got %T", ended.Decided.Effects[0])
	}
	return ended, file
}

func bodyJSON(t *testing.T, body hostile.Of[string]) string {
	t.Helper()
	out, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func untrusted(t *testing.T, text string) string {
	t.Helper()
	return bodyJSON(t, hostile.New(text))
}

func TestTheModelChecks(t *testing.T) {
	if err := brine.Vocabulary.Err(); err != nil {
		t.Fatal(err)
	}
	if err := check.Check(brine.Vocabulary, hoststate.Model); err != nil {
		t.Fatal(err)
	}
}

func TestTheModelDeclaresWhatRustDoes(t *testing.T) {
	w, err := hoststate.New()
	if err != nil {
		t.Fatal(err)
	}
	if w.RunsPerHour() != 1000 || !slices.Equal(w.May(), []effect.Kind{effect.KindFile, effect.KindResolve}) || w.Kind() != "host.state.finding" {
		t.Fatalf("runs %d, may %v, kind %s", w.RunsPerHour(), w.May(), w.Kind())
	}
	if w.Intent() != "File one task for each host check that has been failing long enough, and one when a host's report stops arriving. Close a check's tasks once it has been ok for an hour, and a host's stale tasks once its reports have been current for an hour." {
		t.Fatal(w.Intent())
	}
	identity, err := w.Identify(scanned(t, map[string]string{"mac.json": critical(t)}))
	if err != nil {
		t.Fatal(err)
	}
	if identity.Key != "mac.gh-auth" {
		t.Fatalf("key %q", identity.Key)
	}
}

func TestEveryEndingHasAWorldThatReachesIt(t *testing.T) {
	stale := strings.Replace(critical(t), `"generated_at": "2026-11-10T15:00:00Z"`, `"generated_at": "2026-11-10T14:29:00Z"`, 1)
	worlds := map[string]struct {
		files   map[string]string
		title   string
		body    string
		noSince bool
	}{
		"file/check": {map[string]string{"mac.json": critical(t)},
			(&rules.CheckFinding{Host: "mac", Check: "gh-auth", Status: rules.StatusCritical, Since: time.Date(2026, 11, 10, 14, 50, 0, 0, time.UTC)}).Title(),
			"GH CRITICAL - gh auth status timed out after 20s\nstatus: critical\nsince: 2026-11-10T14:50:00Z", false},
		"file/stale_since": {map[string]string{"mac.json": stale},
			"host-state: no report from mac since 2026-11-10 14:29Z",
			"last report for mac was generated 2026-11-10 14:29Z", false},
		// A missing report now files with a since; only an event stored before that has none.
		"file/stale": {nil, "host-state: no report from mac", "no report file for mac", true},
	}
	var endings []string
	for _, e := range hoststate.Model.Endings() {
		endings = append(endings, e.Step+"/"+e.Rule)
	}
	// The two that close a task are in TestAnEndingResolvesWhatItsOutageFiled.
	endings = slices.DeleteFunc(endings, func(e string) bool { return e == "file/recovered" || e == "file/resumed" })
	if len(endings) != len(worlds) {
		t.Fatalf("model endings %v", endings)
	}
	for _, end := range endings {
		world, ok := worlds[end]
		if !ok {
			t.Fatalf("no world for %s", end)
		}
		t.Run(end, func(t *testing.T) {
			payload := scanned(t, world.files)
			if world.noSince {
				payload = withoutSince(t, payload)
			}
			ended, file := walk(t, payload)
			if got := ended.Step + "/" + ended.Rule; got != end {
				t.Errorf("ended at %s", got)
			}
			if file.Title.String() != world.title {
				t.Errorf("title %q, want %q", file.Title, world.title)
			}
			if file.Target.String() != "task:brined-almanac" {
				t.Errorf("target %q", file.Target)
			}
			if got := bodyJSON(t, file.Body); got != untrusted(t, world.body) {
				t.Errorf("body %s", got)
			}
		})
	}
}

func TestAnEndingResolvesWhatItsOutageFiled(t *testing.T) {
	dir := t.TempDir()
	healthy := func(at time.Time) {
		report := strings.NewReplacer(`"status": 2`, `"status": 0`, "2026-11-10T14:50:00Z", "2026-11-10T13:30:00Z",
			"2026-11-10T15:00:00Z", at.Format(time.RFC3339)).Replace(critical(t))
		if err := os.WriteFile(filepath.Join(dir, "mac.json"), []byte(report), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	episodes := &rules.Episodes{}
	scanAt := func(at time.Time) []workflow.Found {
		healthy(at)
		previous := at.Add(-15 * time.Minute)
		return brine.ScanFindings(hosts(t), dir, at, &previous, episodes)
	}
	if found := scanAt(now); len(found) != 1 {
		t.Fatalf("%+v", found)
	}
	if found := scanAt(now.Add(time.Hour)); len(found) != 1 {
		t.Fatalf("current for exactly the hold is not over it: %+v", found)
	}
	found := scanAt(now.Add(61 * time.Minute))
	wants := []struct{ id, end, filed, evidence string }{
		{"mac/gh-auth/ok/2026-11-10T13:30Z", "file/recovered", "mac.gh-auth", "host-state: gh-auth ok on mac since 2026-11-10 13:30Z"},
		{"mac/stale/ok/2026-11-10T15:00Z", "file/resumed", "mac.stale", "host-state: reports from mac current since 2026-11-10 15:00Z"},
	}
	if len(found) != len(wants) {
		t.Fatalf("%+v", found)
	}
	w, err := hoststate.New()
	if err != nil {
		t.Fatal(err)
	}
	for i, want := range wants {
		ended, err := w.Walk(context.Background(), walktest.Cx{}, found[i].Payload)
		if err != nil {
			t.Fatal(err)
		}
		if found[i].DeliveryID != want.id || ended.Step+"/"+ended.Rule != want.end || len(ended.Decided.Effects) != 1 {
			t.Fatalf("%s ended %s/%s with %+v", found[i].DeliveryID, ended.Step, ended.Rule, ended.Decided.Effects)
		}
		resolve, ok := ended.Decided.Effects[0].(effect.Resolve)
		if !ok {
			t.Fatalf("want a Resolve, got %T", ended.Decided.Effects[0])
		}
		if key, _ := resolve.Item.FiledUnder(); key != want.filed || resolve.Evidence.String() != want.evidence || resolve.Target.String() != "task:brined-almanac" {
			t.Errorf("%s closes what %q filed in %s on %q", want.id, key, resolve.Target, resolve.Evidence)
		}
	}
}

func TestTheBodyStaysUntrusted(t *testing.T) {
	hostileReport := strings.Replace(critical(t), "GH CRITICAL - gh auth status timed out after 20s", "`rm` @someone", 1)
	_, file := walk(t, scanned(t, map[string]string{"mac.json": hostileReport}))
	if got := bodyJSON(t, file.Body); got != untrusted(t, "`rm` @someone\nstatus: critical\nsince: 2026-11-10T14:50:00Z") {
		t.Fatal(got)
	}
}

func TestARunWhoseFilingIsRefusedFails(t *testing.T) {
	var payload map[string]any
	if err := json.Unmarshal(scanned(t, map[string]string{"mac.json": critical(t)}), &payload); err != nil {
		t.Fatal(err)
	}
	payload["since"] = "T14:50Z"
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	w, err := hoststate.New()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Walk(context.Background(), walktest.Cx{}, raw); err == nil {
		t.Fatal("the run filed a finding whose since does not split")
	}
}

func TestAStaleReportFilesOnTheSecondScanInAProcess(t *testing.T) {
	dir := t.TempDir()
	old := strings.Replace(critical(t), "2026-11-10T15:00:00Z", "2000-01-01T00:00:00Z", 1)
	if err := os.WriteFile(filepath.Join(dir, "mac.json"), []byte(old), 0o644); err != nil {
		t.Fatal(err)
	}
	set := providers.New()
	providers.Provide(set, hosts(t))
	providers.Provide(set, &brine.HostReports{Dir: dir})
	w, err := hoststate.New()
	if err != nil {
		t.Fatal(err)
	}
	scanner := workflow.NewScanner(set)
	for i, want := range []int{0, 1} {
		found, err := w.Scan(context.Background(), scanner)
		if err != nil {
			t.Fatal(err)
		}
		if len(found) != want {
			t.Fatalf("scan %d found %+v", i+1, found)
		}
	}
}
