package main

import "testing"

func TestModelsRegisterEachWorkflowNameOnce(t *testing.T) {
	seen := map[string]bool{}
	for _, m := range models {
		if seen[m.Name] {
			t.Errorf("%s is registered twice", m.Name)
		}
		seen[m.Name] = true
	}
}
