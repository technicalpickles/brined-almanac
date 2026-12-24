package compare_test

import (
	"context"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/technicalpickles/brined-almanac/compare"
)

func TestARunKeyThatDiffersDisagrees(t *testing.T) {
	got := compare.Compare(compare.Case{Name: "x"}, compare.Side{Ingest: "queued", Key: "w=a"}, compare.Side{Ingest: "queued", Key: "w=b"}).Differences
	if !reflect.DeepEqual(got, []string{`run key: rust "w=a", go "w=b"`}) {
		t.Errorf("%q", got)
	}
}

func TestAResolveThatClosesAnotherFilingDisagrees(t *testing.T) {
	closing := func(closes string) compare.Side {
		return compare.Side{Runs: []compare.Run{{Workflow: "w", Resolved: []compare.Resolved{{Key: "{run}:0", Closes: closes}}}}}
	}
	got := compare.Compare(compare.Case{Name: "x"}, closing("filed [run-1:0]"), closing("filed []")).Differences
	if !reflect.DeepEqual(got, []string{"run 1 resolved: rust [{run}:0 closes filed [run-1:0]], go [{run}:0 closes filed []]"}) {
		t.Errorf("%q", got)
	}
}

func TestScansAreComparedFindingByFinding(t *testing.T) {
	const secret = "SECRET-EVENT-TEXT"
	found := func(id, key, body string) compare.Found {
		return compare.Found{DeliveryID: id, Kind: "k", Key: key, Payload: map[string]any{"body": body, "host": "h"}}
	}
	scans := func(found ...compare.Found) compare.Side {
		return compare.Side{Scans: []compare.Scan{{Found: found, Queued: len(found)}}}
	}
	base := scans(found("a", "w=a", secret), found("b", "w=b", "same"))
	withCounts := scans(found("a", "w=a", secret), found("b", "w=b", "same"))
	withCounts.Scans[0].Queued, withCounts.Scans[0].Unchanged = 1, 1
	failed := scans()
	failed.Scans[0].Error = "no"
	more := found("a", "w=a", secret)
	more.Payload["extra"] = 1
	tests := map[string]struct {
		golang compare.Side
		want   []string
	}{
		"the same":        {base, nil},
		"a finding gone":  {scans(found("a", "w=a", secret)), []string{`scan 1 found: rust only "b"`}},
		"another finding": {scans(found("a", "w=a", secret), found("b", "w=b", "same"), found("c", "", "")), []string{`scan 1 found: go only "c"`}},
		"another order":   {scans(found("b", "w=b", "same"), found("a", "w=a", secret)), []string{`scan 1 found in another order: rust "a", go "b"`}},
		"another key":     {scans(found("a", "w=z", secret), found("b", "w=b", "same")), []string{`scan 1 finding "a" run key: rust "w=a", go "w=z"`}},
		"another payload": {scans(found("a", "w=a", "other"), found("b", "w=b", "same")), []string{`scan 1 finding "a" payload: body differs`}},
		"another field":   {scans(more, found("b", "w=b", "same")), []string{`scan 1 finding "a" payload: extra is go only`}},
		"another count":   {withCounts, []string{"scan 1 backfill: rust 2 queued 0 unchanged 0 rejected, go 1 queued 1 unchanged 0 rejected"}},
		"a failed scan":   {failed, []string{`scan 1 error: rust (none), go "no"`, `scan 1 found: rust only "a"`, `scan 1 found: rust only "b"`}},
		"a scan too few":  {compare.Side{}, []string{"scans: rust 1, go 0"}},
	}
	for name, tc := range tests {
		got := compare.Compare(compare.Case{Name: "x"}, base, tc.golang).Differences
		if !reflect.DeepEqual(got, tc.want) {
			t.Errorf("%s: %q", name, got)
		}
		if strings.Contains(strings.Join(got, ""), secret) {
			t.Errorf("%s: the report carries a payload's text: %q", name, got)
		}
	}
}

// TestTheGoSideRunsAScanCaseInOneStore rescans a report that still fails, which must find the same
// thing and file nothing more.
func TestTheGoSideRunsAScanCaseInOneStore(t *testing.T) {
	path := filepath.Join(t.TempDir(), "case.json")
	report := `{"box": {"host": "box", "generated_at": "2026-11-11T12:00:00Z", "interval_seconds": 300,
	  "checks": [{"name": "timer", "status": 2, "since": "2026-11-11T11:00:00Z", "output": "failed"}]}}`
	text := `{"about": "", "hosts": "[[host]]\nname = \"box\"\nproject = \"homelab\"\n", "scans": [
	  {"now": "2026-11-11T12:00:00Z", "reports": ` + report + `}, {"now": "2026-11-11T12:10:00Z"}]}`
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
	golang, err := compare.NewGolang(models)
	if err != nil {
		t.Fatal(err)
	}
	side, err := golang.Side(context.Background(), compare.Case{Name: "x", Kind: "host-state", Path: path, Scan: true})
	if err != nil {
		t.Fatal(err)
	}
	if len(side.Scans) != 2 {
		t.Fatalf("%+v", side)
	}
	first, second := side.Scans[0], side.Scans[1]
	if first.Queued != 1 || len(first.Runs) != 1 || len(first.Runs[0].Filed) != 1 {
		t.Errorf("first scan %+v", first)
	}
	if second.Unchanged != 1 || len(second.Runs) != 0 || second.Found[0].DeliveryID != first.Found[0].DeliveryID {
		t.Errorf("second scan %+v", second)
	}
}

func TestAnExpectedReportPassesAndAnyOtherNamesWhatChanged(t *testing.T) {
	dir, _ := oneCase(t, "host.state.finding", stale, staleFiled(t, "other", "host-state: no report from mac"))
	report, err := run(t, "compare", "--fixtures", dir)
	if err == nil {
		t.Fatal("agreed")
	}
	expect := filepath.Join(t.TempDir(), "expected")
	write := func(text string) {
		if err := os.WriteFile(expect, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(report)
	if _, err := run(t, "compare", "--fixtures", dir, "--expect", expect); err != nil {
		t.Errorf("the expected report failed: %v", err)
	}
	write(strings.Replace(report, `rust "other"`, `rust "gone"`, 1))
	_, err = run(t, "compare", "--fixtures", dir, "--expect", expect)
	if err == nil || !strings.Contains(err.Error(), `new:  run 1 workflow: rust "other"`) || !strings.Contains(err.Error(), `gone: run 1 workflow: rust "gone"`) {
		t.Errorf("%v", err)
	}
}
