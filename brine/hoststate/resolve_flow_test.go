package hoststate_test

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ivy/almanac/clock"
	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/runtime"
	"github.com/ivy/almanac/skift"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/brine/hoststate"
	rules "github.com/technicalpickles/brined-almanac/hoststate"
)

type skiftNode struct {
	title   string
	labels  []string
	done    bool
	blocked bool
}

// fakeSkift is the part of skift upstream's tracker calls. Like skift 0.6.0, it refuses to
// complete a node that something open still blocks.
type fakeSkift struct {
	mu    sync.Mutex
	nodes []*skiftNode
}

func (s *fakeSkift) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var request struct {
		Filter struct {
			Labels, AnyLabels []string
			Status            string
		}
		Ops []struct {
			CreateNode *struct {
				Title  string
				Labels []string
			}
			CompleteNode *struct{ Node string }
		}
	}
	if err := json.NewDecoder(r.Body).Decode(&request); err != nil {
		http.Error(w, "{}", http.StatusBadRequest)
		return
	}
	reply := map[string]any{}
	switch path.Base(r.URL.Path) {
	case "ListNodes":
		listed := []any{}
		for i, n := range s.nodes {
			has := func(label string) bool { return slices.Contains(n.labels, label) }
			f := request.Filter
			if (f.Status != "" && n.done) || (len(f.AnyLabels) > 0 && !slices.ContainsFunc(f.AnyLabels, has)) ||
				slices.ContainsFunc(f.Labels, func(l string) bool { return !has(l) }) {
				continue
			}
			listed = append(listed, map[string]any{"number": fmt.Sprint(i + 1), "status": map[bool]string{false: "open", true: "done"}[n.done], "labels": n.labels})
		}
		reply["nodes"] = listed
	case "ApplyPatch":
		for _, op := range request.Ops {
			if c := op.CreateNode; c != nil {
				s.nodes = append(s.nodes, &skiftNode{title: c.Title, labels: c.Labels})
			}
			if c := op.CompleteNode; c != nil {
				var number int
				_, _ = fmt.Sscanf(c.Node, "#%d", &number)
				n := s.nodes[number-1]
				if n.blocked {
					w.WriteHeader(http.StatusBadRequest)
					reply["code"] = "failed_precondition"
					break
				}
				n.done = true
			}
		}
	}
	_ = json.NewEncoder(w).Encode(reply)
}

// status is each node's title and whether it is open or done.
func (s *fakeSkift) status() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []string
	for _, n := range s.nodes {
		out = append(out, map[bool]string{false: "open: ", true: "done: "}[n.done]+strings.TrimPrefix(n.title, "host-state: "))
	}
	return out
}

func (s *fakeSkift) block(number int, blocked bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.nodes[number-1].blocked = blocked
}

// daemon is host-state on almanac's runtime, filing to upstream's skift tracker.
type daemon struct {
	t        *testing.T
	dir      string
	clock    *clock.Fake
	rt       *runtime.Runtime
	episodes *rules.Episodes
	skift    *fakeSkift
}

func newDaemon(t *testing.T) *daemon {
	t.Helper()
	fake := &fakeSkift{}
	server := httptest.NewServer(fake)
	t.Cleanup(server.Close)
	w, err := hoststate.New()
	if err != nil {
		t.Fatal(err)
	}
	set := providers.New()
	providers.Provide[effect.Tracker](set, skift.NewTracker(server.URL))
	at := clock.NewFake(now)
	rt := runtime.New([]workflow.Registered{w}, set, runtime.InMode(effect.Live), runtime.WithClock(at))
	return &daemon{t: t, dir: t.TempDir(), clock: at, rt: rt, episodes: &rules.Episodes{}, skift: fake}
}

// scan advances the clock, scans a report whose checks have had their status since a time, and
// settles. It returns why each delivery that failed did.
func (d *daemon) scan(advance time.Duration, checks map[string]reading) []error {
	d.t.Helper()
	d.clock.Advance(advance)
	at := d.clock.Now()
	report := map[string]any{"host": "mac", "generated_at": at, "interval_seconds": 300}
	var list []any
	for name, c := range checks {
		list = append(list, map[string]any{"name": name, "status": c.status, "since": c.since, "output": ""})
	}
	report["checks"] = list
	raw, err := json.Marshal(report)
	if err != nil {
		d.t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(d.dir, "mac.json"), raw, 0o644); err != nil {
		d.t.Fatal(err)
	}
	previous := at.Add(-15 * time.Minute)
	for _, found := range brine.ScanFindings(hosts(d.t), d.dir, at, &previous, d.episodes) {
		if _, err := d.rt.Ingest(context.Background(), runtime.Envelope{Source: "scan", DeliveryID: found.DeliveryID, Kind: found.Kind, Payload: found.Payload}); err != nil {
			d.t.Fatal(err)
		}
	}
	return d.settle()
}

func (d *daemon) settle() []error {
	d.t.Helper()
	var failed []error
	for {
		ran, err := d.rt.Drain(context.Background())
		if err != nil {
			d.t.Fatal(err)
		}
		delivered, err := d.rt.Deliver(context.Background())
		if err != nil {
			d.t.Fatal(err)
		}
		for _, delivery := range delivered {
			if delivery.Err != nil {
				failed = append(failed, delivery.Err)
			}
		}
		if len(ran) == 0 && len(delivered) == 0 {
			return failed
		}
	}
}

func (d *daemon) want(want ...string) {
	d.t.Helper()
	if got := d.skift.status(); !slices.Equal(got, want) {
		d.t.Fatalf("got  %q\nwant %q", got, want)
	}
}

type reading struct {
	status int
	since  time.Time
}

func broken(since time.Time) reading { return reading{2, since} }
func fine(since time.Time) reading   { return reading{0, since} }

func TestARecoveredCheckCompletesItsNodeAndLeavesAnotherChecksOpen(t *testing.T) {
	d := newDaemon(t)
	broke := now.Add(-time.Hour)
	d.scan(0, map[string]reading{"timer": broken(broke)})
	d.scan(5*time.Minute, map[string]reading{"timer": broken(broke), "site": broken(broke)})
	d.want("open: timer critical on mac since 2026-11-10 14:00Z", "open: site critical on mac since 2026-11-10 14:00Z")
	d.scan(100*time.Minute, map[string]reading{"timer": fine(now.Add(30 * time.Minute)), "site": broken(broke)})
	d.want("done: timer critical on mac since 2026-11-10 14:00Z", "open: site critical on mac since 2026-11-10 14:00Z")
}

// skift 0.6.0 refuses to complete a node past an open blocker, such as a gate someone put on it.
// The node has to stay open, and close by itself once the blocker is gone.
func TestABlockedNodeStaysOpenAndClosesOnceItsBlockerIsDone(t *testing.T) {
	d := newDaemon(t)
	d.scan(0, map[string]reading{"timer": broken(now.Add(-time.Hour))})
	d.skift.block(1, true)
	healed := map[string]reading{"timer": fine(now.Add(30 * time.Minute))}
	failed := d.scan(105*time.Minute, healed)
	if len(failed) != 1 || !strings.Contains(failed[0].Error(), "failed_precondition") {
		t.Fatalf("want one refusal, got %v", failed)
	}
	d.want("open: timer critical on mac since 2026-11-10 14:00Z")
	if failed := d.scan(15*time.Minute, healed); len(failed) != 1 {
		t.Fatalf("want it tried again, got %v", failed)
	}
	d.skift.block(1, false)
	if failed := d.scan(15*time.Minute, healed); len(failed) != 0 {
		t.Fatal(failed)
	}
	d.want("done: timer critical on mac since 2026-11-10 14:00Z")
}
