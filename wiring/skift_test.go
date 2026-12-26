package wiring_test

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/hostile"
	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/runtime"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/brine/hoststate"
	"github.com/technicalpickles/brined-almanac/internal/fakeskift"
	"github.com/technicalpickles/brined-almanac/wiring"
)

// importedLabel is the first 16 hex of SHA-256("run-1:0"), as bin/skift-import-taskwarrior in
// dotfiles labels a task whose almanac_key is run-1:0.
const importedLabel = "almanac-key:51083ea92b5ca020"

// prodShape is the variables compose.prod.yaml and prod.env give the almanac, with none of their
// values: the compose file still passes the TaskChampion client id and secret.
func prodShape(skift string) map[string]string {
	return map[string]string{
		"DATABASE_URL":                   "postgres://db",
		"SKIFT_ADDRESS":                  skift,
		"TASKCHAMPION_CLIENT_ID":         clientID,
		"TASKCHAMPION_ENCRYPTION_SECRET": "s3cret-as-stored",
	}
}

func TestASkiftAddressPutsSkiftOnTheTasksSide(t *testing.T) {
	r := route(t, choose(t, map[string]string{"DATABASE_URL": "postgres://db", "SKIFT_ADDRESS": "https://skift.example.test"}))
	if r.Tasks != (wiring.SkiftTasks{Address: "https://skift.example.test"}) {
		t.Fatalf("got %v", r)
	}
}

func TestLeftoverTaskchampionSecretsAreIgnoredWithASkiftAddress(t *testing.T) {
	r := route(t, choose(t, prodShape("http://skift.example.test")))
	if r.Tasks != (wiring.SkiftTasks{Address: "http://skift.example.test"}) {
		t.Fatalf("got %v", r)
	}
}

func TestSkiftAndTaskchampionTogetherAreAnError(t *testing.T) {
	env := taskchampion(map[string]string{"DATABASE_URL": "postgres://db", "SKIFT_ADDRESS": "https://skift.example.test"})
	if err := chooseErr(t, env); err != "SKIFT_ADDRESS and TASKCHAMPION_SYNC_URL are both set" {
		t.Fatal(err)
	}
}

func TestSkiftWithoutADatabaseMeansStoreRequired(t *testing.T) {
	if choice := choose(t, map[string]string{"SKIFT_ADDRESS": "https://skift.example.test"}); choice != (wiring.StoreRequired{}) {
		t.Fatalf("got %v", choice)
	}
}

func TestAnEmptySkiftAddressIsNotSet(t *testing.T) {
	r := route(t, choose(t, map[string]string{"DATABASE_URL": "postgres://db", "SKIFT_ADDRESS": ""}))
	if r.Tasks != (wiring.LogTasks{}) {
		t.Fatalf("got %v", r)
	}
}

func TestASkiftAddressWithoutASchemeOrAbsolutePathIsAnError(t *testing.T) {
	for _, bad := range []string{"skift.example.test", "skift.example.test:8080", "run/skift.sock"} {
		err := chooseErr(t, map[string]string{"DATABASE_URL": "postgres://db", "SKIFT_ADDRESS": bad})
		if err != "SKIFT_ADDRESS is not an http(s) URL or an absolute socket path" {
			t.Errorf("%s: %s", bad, err)
		}
	}
	for _, good := range []string{"http://skift.example.test", "https://skift.example.test", "/run/skift.sock"} {
		route(t, choose(t, map[string]string{"DATABASE_URL": "postgres://db", "SKIFT_ADDRESS": good}))
	}
}

func startupLine(t *testing.T, pairs map[string]string, live bool) string {
	t.Helper()
	return wiring.StartupLine(choose(t, pairs), live)
}

func TestTheStartupLineNamesTheModeAndBothSides(t *testing.T) {
	pairs := map[string]string{"DATABASE_URL": "postgres://x", "GITHUB_TOKEN": "ghp_invented", "SKIFT_ADDRESS": "https://skift.example.test:8443"}
	for _, c := range []struct {
		got, want string
	}{
		{startupLine(t, pairs, true), "mode=live issues=github tasks=skift(https://skift.example.test:8443)"},
		{startupLine(t, pairs, false), "mode=dry-run issues=github tasks=skift(https://skift.example.test:8443)"},
		{startupLine(t, nil, false), "mode=dry-run issues=log tasks=log"},
		{startupLine(t, taskchampion(map[string]string{"DATABASE_URL": "postgres://x"}), true), "mode=live issues=log tasks=taskwarrior"},
		{startupLine(t, map[string]string{"GITHUB_TOKEN": "ghp_invented"}, true), "mode=live issues=unavailable tasks=unavailable (DATABASE_URL is not set, so no finding can be filed)"},
	} {
		if c.got != c.want {
			t.Errorf("got  %q\nwant %q", c.got, c.want)
		}
	}
}

func TestTheStartupLineAndARouteNeverCarryASecretOrACredential(t *testing.T) {
	credentialed := map[string]string{
		"DATABASE_URL":  "postgres://dbuser:dbpass@db.example.test/x",
		"GITHUB_TOKEN":  "ghp_invented",
		"SKIFT_ADDRESS": "https://user:hunter2@skift.example.test/api?token=abc#f",
	}
	if got := startupLine(t, credentialed, true); got != "mode=live issues=github tasks=skift(https://skift.example.test)" {
		t.Error(got)
	}
	got := startupLine(t, taskchampion(map[string]string{"DATABASE_URL": "postgres://x"}), true)
	for _, secret := range []string{"s3cret", clientID, "sync.example"} {
		if strings.Contains(got, secret) {
			t.Errorf("shows %s: %s", secret, got)
		}
	}
	socket := map[string]string{"DATABASE_URL": "postgres://x", "SKIFT_ADDRESS": "/run/skift/skift.sock"}
	if got := startupLine(t, socket, true); got != "mode=live issues=log tasks=skift(unix socket)" {
		t.Error(got)
	}
	r := route(t, choose(t, credentialed))
	for _, verb := range []string{"%v", "%+v", "%#v", "%s"} {
		for _, shown := range []string{fmt.Sprintf(verb, r), fmt.Sprintf(verb, r.Tasks), fmt.Sprintf(verb, wiring.Choice(r))} {
			for _, secret := range []string{"ghp_", "hunter2", "abc", "user"} {
				if strings.Contains(shown, secret) {
					t.Errorf("%s shows %s", verb, shown)
				}
			}
		}
	}
}

func tracker(t *testing.T, address string) effect.Tracker {
	t.Helper()
	return wiring.TrackerFrom(choose(t, prodShape(address)))
}

func taskIssue(target string) effect.Issue {
	return effect.Issue{Title: "title", Target: hostile.MustParseSlug(target), Body: hostile.New("synthetic body")}
}

func TestATaskTargetFilesIntoTheBareProjectWithTheImportedKeyLabel(t *testing.T) {
	skift := fakeskift.New(t)
	if err := tracker(t, skift.URL).File(context.Background(), "run-1:0", taskIssue("task:homelab.backup")); err != nil {
		t.Fatal(err)
	}
	calls := skift.Calls()
	if got := skift.Methods(); !slices.Equal(got, []string{"GetProject", "ListNodes", "ApplyPatch"}) {
		t.Fatal(got)
	}
	sent, err := json.Marshal([]any{calls[0].Request["project"], calls[1].Request["filter"], calls[2].Request["project"]})
	if err != nil {
		t.Fatal(err)
	}
	if want := `["homelab.backup",{"labels":["almanac","` + importedLabel + `"],"projects":["homelab.backup"]},"homelab.backup"]`; string(sent) != want {
		t.Errorf("got  %s\nwant %s", sent, want)
	}
	op := calls[2].Request["ops"].([]any)[0].(map[string]any)["createNode"].(map[string]any)
	if want := []any{"almanac", importedLabel, "untrusted-input"}; !reflect.DeepEqual(op["labels"], want) {
		t.Errorf("labels %v, want %v", op["labels"], want)
	}
}

func TestATaskTheImportAlreadyBroughtAcrossIsNotFiledAgain(t *testing.T) {
	skift := fakeskift.New(t)
	skift.Nodes = []map[string]any{{"number": "1"}}
	if err := tracker(t, skift.URL).File(context.Background(), "run-1:0", taskIssue("task:picklehome")); err != nil {
		t.Fatal(err)
	}
	if got := skift.Methods(); !slices.Equal(got, []string{"GetProject", "ListNodes"}) {
		t.Fatal(got)
	}
}

func TestAskAndResolveAlsoGetTheBareProject(t *testing.T) {
	skift := fakeskift.New(t)
	target := hostile.MustParseSlug("task:picklehome")
	to := tracker(t, skift.URL)
	if err := to.Ask(context.Background(), "k", effect.Question{Question: "question?", Target: target, Body: hostile.New("b")}); err != nil {
		t.Fatal(err)
	}
	filed := skift.Calls()
	if got := filed[len(filed)-1].Request["project"]; got != "picklehome" {
		t.Errorf("ask went to %v", got)
	}
	skift.Nodes = []map[string]any{{"number": "7", "status": "open", "labels": []string{"almanac"}}}
	if err := to.Resolve(context.Background(), "k2", effect.Closing{Target: target, Keys: []string{"k"}, Evidence: "evidence"}); err != nil {
		t.Fatal(err)
	}
	calls := skift.Calls()
	closed := calls[len(calls)-1]
	if closed.Method != "ApplyPatch" || closed.Request["project"] != "picklehome" {
		t.Fatalf("got %v", closed)
	}
	op := closed.Request["ops"].([]any)[0].(map[string]any)["completeNode"].(map[string]any)
	if op["node"] != "#7" {
		t.Errorf("completed %v", op["node"])
	}
}

func TestSkiftCheckOnlyReads(t *testing.T) {
	skift := fakeskift.New(t)
	if err := wiring.SkiftCheck(context.Background(), skift.URL); err != nil {
		t.Fatal(err)
	}
	if got := skift.Methods(); !slices.Equal(got, []string{"ListNodes"}) {
		t.Fatal(got)
	}
	// Without a label no node carries, upstream's client would page the whole graph.
	want := map[string]any{"labels": []any{"almanac-sync-check"}}
	if got := skift.Calls()[0].Request["filter"]; !reflect.DeepEqual(got, want) {
		t.Errorf("filter %v, want %v", got, want)
	}
}

func TestSkiftCheckFailsWhenNothingAnswers(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := "http://" + listener.Addr().String()
	_ = listener.Close()
	if err := wiring.SkiftCheck(context.Background(), address); err == nil || !strings.Contains(err.Error(), "could not be reached") {
		t.Fatal(err)
	}
}

// hostStateRun scans a report with a critical check through host-state on almanac's runtime,
// with the providers the binary would have, and returns the fake skift it was pointed at.
func hostStateRun(t *testing.T, switches map[string]string) *fakeskift.Skift {
	t.Helper()
	skift := fakeskift.New(t)
	dir := t.TempDir()
	now := time.Now().UTC()
	report, err := json.Marshal(map[string]any{
		"host": "mac", "generated_at": now, "interval_seconds": 300,
		"checks": []any{map[string]any{"name": "timer", "status": 2, "since": now.Add(-time.Hour), "output": ""}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "mac.json"), report, 0o644); err != nil {
		t.Fatal(err)
	}
	pairs := prodShape(skift.URL)
	pairs["HOST_STATE_REPORTS"] = dir
	pairs["HOST_STATE_EPISODES"] = filepath.Join(t.TempDir(), "episodes.json")
	for name, value := range switches {
		pairs[name] = value
	}
	env := envOf(pairs)
	state := runtime.SwitchesFrom(false, env)
	set, err := wiring.Providers(env, state)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := providers.Lookup[effect.Tracker](set); !ok {
		t.Fatal("no tracker")
	}
	w, err := hoststate.New()
	if err != nil {
		t.Fatal(err)
	}
	rt := runtime.New([]workflow.Registered{w}, set, runtime.Switched(state))
	ctx := context.Background()
	found, err := rt.Backfill(ctx, nil)
	if err != nil || found.Queued == 0 {
		t.Fatal(found, err)
	}
	ran, err := rt.Drain(ctx)
	if err != nil || len(ran) == 0 {
		t.Fatal("nothing ran", err)
	}
	if _, err := rt.Deliver(ctx); err != nil {
		t.Fatal(err)
	}
	return skift
}

func TestALiveRunFilesToSkift(t *testing.T) {
	skift := hostStateRun(t, map[string]string{"ALMANAC_MODE": "live"})
	if !slices.Contains(skift.Methods(), "ApplyPatch") {
		t.Fatal(skift.Methods())
	}
}

func TestADryRunAndAReadOnlyRunWriteNothing(t *testing.T) {
	for name, switches := range map[string]map[string]string{
		"dry run":   {},
		"read-only": {"ALMANAC_MODE": "live", "ALMANAC_READ_ONLY": "1"},
	} {
		t.Run(name, func(t *testing.T) {
			if got := hostStateRun(t, switches).Methods(); len(got) != 0 {
				t.Fatal(got)
			}
		})
	}
}
