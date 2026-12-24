package site

import (
	"os"
	"strings"
	"testing"
	"time"
)

const validLoop = `
[[lap]]
title = "one"

[[lap.step]]
date = 2026-11-10
who = "code"
what = "noticed"
left = "an issue"

[[lap]]
title = "two"

[[lap.step]]
date = 2026-11-21
who = "me"
what = "closed"
left = "a closed issue"

[[piece]]
name = "almanac"
state = "running"
checked = 2026-12-24
basis = "the log"
`

func TestParse(t *testing.T) {
	today := time.Date(2026, 12, 24, 0, 0, 0, 0, time.UTC)

	// change replaces the first old with new in the valid document.
	change := func(old, new string) string {
		t.Helper()
		if !strings.Contains(validLoop, old) {
			t.Fatalf("the valid document has no %q", old)
		}
		return strings.Replace(validLoop, old, new, 1)
	}
	lapsStart := strings.Index(validLoop, "[[lap]]")
	piecesStart := strings.Index(validLoop, "[[piece]]")

	cases := []struct {
		name, text, want string
	}{
		{"valid", validLoop, ""},
		{"unknown actor", change(`who = "code"`, `who = "robot"`), `unknown actor "robot"`},
		{"no who", change(`who = "code"`, ``), "lap 1, step 1: no who"},
		{"unknown state", change(`state = "running"`, `state = "live"`), `unknown state "live"`},
		{"no state", change(`state = "running"`, ``), "piece 1: no state"},
		{"misspelled key", change(`who = "code"`, "who = \"code\"\nwhom = \"me\""), "unknown key lap.step.whom"},
		{"no date", change(`date = 2026-11-10`, ``), "lap 1, step 1: no date"},
		{"no what", change(`what = "noticed"`, ``), "lap 1, step 1: no what"},
		{"no left", change(`left = "an issue"`, ``), "lap 1, step 1: no left"},
		{"out of order", change(`date = 2026-11-21`, `date = 2026-11-09`), "lap 2, step 1: dated before the step above it"},
		{"no title", change(`title = "one"`, ``), "lap 1: no title"},
		{"no name", change(`name = "almanac"`, ``), "piece 1: no name"},
		{"no checked", change(`checked = 2026-12-24`, ``), "piece 1: no checked date"},
		{"checked tomorrow", change(`checked = 2026-12-24`, `checked = 2026-12-25`), "piece 1: checked in the future"},
		{"no basis", change(`basis = "the log"`, ``), "piece 1: no basis"},
		{"no steps", "[[lap]]\ntitle = \"empty\"\n" + validLoop[piecesStart:], "lap 1: no steps"},
		{"no laps", validLoop[piecesStart:], "no laps"},
		{"no pieces", validLoop[lapsStart:piecesStart], "no pieces"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			loop, err := Parse(c.text, today)
			if c.want != "" {
				if err == nil || !strings.Contains(err.Error(), c.want) {
					t.Fatalf("error = %v, want it to contain %q", err, c.want)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if len(loop.Laps) != 2 || len(loop.Laps[0].Steps) != 1 || len(loop.Laps[1].Steps) != 1 || len(loop.Pieces) != 1 {
				t.Fatalf("got %+v, want 2 laps of 1 step and 1 piece", loop)
			}
		})
	}
}

func TestLoopTOML(t *testing.T) {
	text, err := os.ReadFile("loop.toml")
	if err != nil {
		t.Fatal(err)
	}
	loop, err := Parse(string(text), time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	if len(loop.Laps) != 2 || len(loop.Laps[0].Steps) != 3 || len(loop.Laps[1].Steps) != 3 {
		t.Errorf("laps = %+v, want 2 of 3 steps", loop.Laps)
	}
	if len(loop.Pieces) != 6 {
		t.Errorf("got %d pieces, want 6", len(loop.Pieces))
	}
}
