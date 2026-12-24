package main

import (
	"slices"
	"testing"
)

func TestTheWorkflowsHaveRustsNamesInRustsScanOrder(t *testing.T) {
	var names []string
	for _, m := range models {
		names = append(names, m.Name)
	}
	if want := []string{"host-state", "bugsink-issues", "security-alerts"}; !slices.Equal(names, want) {
		t.Errorf("%v, want %v as in src/workflows/mod.rs", names, want)
	}
}
