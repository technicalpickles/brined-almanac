// Package fakeskift answers the calls upstream's skift client makes, and records them.
package fakeskift

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path"
	"slices"
	"sync"
	"testing"
)

// Call is one request: its method, such as ApplyPatch, and its JSON.
type Call struct {
	Method  string
	Request map[string]any
}

// Skift knows every project. ListNodes answers with Nodes, whatever the filter.
type Skift struct {
	URL   string
	Nodes []map[string]any

	mu    sync.Mutex
	calls []Call
}

// New is a fake skift answering until the test ends.
func New(t testing.TB) *Skift {
	t.Helper()
	s := &Skift{}
	server := httptest.NewServer(s)
	t.Cleanup(server.Close)
	s.URL = server.URL
	return s
}

func (s *Skift) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	call := Call{Method: path.Base(r.URL.Path)}
	if err := json.NewDecoder(r.Body).Decode(&call.Request); err != nil {
		http.Error(w, "{}", http.StatusBadRequest)
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls = append(s.calls, call)
	reply := map[string]any{}
	if call.Method == "ListNodes" {
		reply["nodes"] = s.Nodes
	}
	_ = json.NewEncoder(w).Encode(reply)
}

// Calls are the requests so far.
func (s *Skift) Calls() []Call {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.calls)
}

// Methods are the methods of Calls, in order.
func (s *Skift) Methods() []string {
	var methods []string
	for _, c := range s.Calls() {
		methods = append(methods, c.Method)
	}
	return methods
}
