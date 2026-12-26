package wiring_test

import (
	"testing"

	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/runtime"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/wiring"
)

func openNodes(t *testing.T, pairs map[string]string) brine.OpenNodes {
	t.Helper()
	env := envOf(pairs)
	set, err := wiring.Providers(env, runtime.SwitchesFrom(false, env))
	if err != nil {
		t.Fatal(err)
	}
	open, ok := providers.Lookup[brine.OpenNodes](set)
	if !ok {
		t.Fatal("no provider, so the scan would fail start-up")
	}
	return open
}

func TestOnlyASkiftTasksSideGivesTheScanOpenNodesToAskAbout(t *testing.T) {
	if openNodes(t, prodShape("http://skift.example.test")).Client == nil {
		t.Error("tasks go to skift and the scan cannot ask it")
	}
	for name, pairs := range map[string]map[string]string{
		"nothing":     nil,
		"taskwarrior": taskchampion(map[string]string{"DATABASE_URL": "postgres://db"}),
		"no database": {"SKIFT_ADDRESS": "http://skift.example.test"},
	} {
		if openNodes(t, pairs).Client != nil {
			t.Errorf("%s: asks skift", name)
		}
	}
}
