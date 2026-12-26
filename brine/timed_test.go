package brine_test

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"testing"

	"github.com/ivy/almanac/engine"
	"github.com/ivy/almanac/model"
	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/brine/bugsinkissues"
	"github.com/technicalpickles/brined-almanac/brine/hoststate"
	"github.com/technicalpickles/brined-almanac/brine/securityalerts"
	hostrules "github.com/technicalpickles/brined-almanac/hoststate"
)

type scanLine struct {
	Msg      string   `json:"msg"`
	Workflow string   `json:"workflow"`
	Seconds  *float64 `json:"seconds"`
	OK       *bool    `json:"ok"`
}

// scanLogged runs m's scan on set and returns the one line it logged about it.
func scanLogged(t *testing.T, m model.Workflow, set *providers.Set) (scanLine, error) {
	t.Helper()
	w, err := engine.New(brine.Vocabulary, m)
	if err != nil {
		t.Fatal(err)
	}
	var log bytes.Buffer
	before := slog.Default()
	slog.SetDefault(slog.New(slog.NewJSONHandler(&log, nil)))
	defer slog.SetDefault(before)

	_, scanErr := w.Scan(context.Background(), workflow.NewScanner(set))

	var line scanLine
	if err := json.Unmarshal(log.Bytes(), &line); err != nil {
		t.Fatalf("want one JSON log line, got %q: %v", log.String(), err)
	}
	if line.Msg != "workflow scan finished" || line.Workflow != w.Name() || line.Seconds == nil || line.OK == nil {
		t.Errorf("got %q for workflow %s", log.String(), w.Name())
	}
	return line, scanErr
}

func TestAFailedScanOfEveryWorkflowLogsItsTime(t *testing.T) {
	for _, m := range []model.Workflow{hoststate.Model, bugsinkissues.Model, securityalerts.Model} {
		line, err := scanLogged(t, m, providers.New())
		if err == nil {
			t.Fatal("a scan with no providers should fail")
		}
		if line.OK == nil || *line.OK {
			t.Errorf("%s: a failed scan logged ok", line.Workflow)
		}
	}
}

func TestAScanThatWorksLogsItsTimeAsOK(t *testing.T) {
	set := providers.New()
	set = providers.Provide(set, hostrules.Hosts{})
	set = providers.Provide(set, &brine.HostReports{Dir: t.TempDir()})

	line, err := scanLogged(t, hoststate.Model, set)

	if err != nil {
		t.Fatal(err)
	}
	if line.OK == nil || !*line.OK {
		t.Error("a scan that worked did not log ok")
	}
}
