package compare

import (
	"bytes"
	"context"
	"testing"

	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/hostile"

	"github.com/technicalpickles/brined-almanac/wiring"
)

// No Go workflow resolves yet, so this holds the reading of Go's LogTracker to what it prints, and
// to what Rust's prints for the same item.
func TestAResolveIsReadTheSameFromEitherLogTracker(t *testing.T) {
	target := hostile.MustParseSlug("task:x")
	tests := []struct {
		closing effect.Closing
		rust    string
		want    string
	}{
		{effect.Closing{Target: target, Keys: []string{"run-1:0", "run-2:0"}}, `Filed(["run-1:0", "run-2:0"])`, "filed [run-1:0 run-2:0]"},
		{effect.Closing{Target: target}, `Filed([])`, "filed []"},
		{effect.Closing{Target: target, Name: hostile.MustParseSlug("12")}, `Named(Slug("12"))`, "named 12"},
	}
	for _, tc := range tests {
		tc.closing.Evidence = "evidence"
		var printed bytes.Buffer
		if err := (wiring.LogTracker{Out: &printed}).Resolve(context.Background(), "run-3:0", tc.closing); err != nil {
			t.Fatal(err)
		}
		for side, text := range map[string]string{
			"go":   printed.String(),
			"rust": "RESOLVE key=run-3:0 target=task:x item=" + tc.rust + "\nevidence\n",
		} {
			got, err := parseFilings(text)
			if err != nil || len(got) != 1 || got[0].key != "run-3:0" || got[0].closes != tc.want {
				t.Errorf("%s: %+v %v, want %s", side, got, err, tc.want)
			}
		}
	}
}

func TestRunsAreReadInTheOrderTheyWereQueued(t *testing.T) {
	runs := []Run{{Workflow: "none"}, {Workflow: "ten"}, {Workflow: "two"}}
	ids := []string{"", "run-10", "run-2"}
	if err := fileUnder(runs, ids, []filing{{key: "run-10:0"}}); err != nil {
		t.Fatal(err)
	}
	if runs[0].Workflow != "two" || runs[1].Workflow != "ten" || runs[2].Workflow != "none" || len(runs[1].Filed) != 1 {
		t.Errorf("%+v", runs)
	}
}
