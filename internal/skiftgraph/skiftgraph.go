// Package skiftgraph is a skift that keeps its nodes, for tests and for compare. It answers the
// calls upstream's tracker and the security-alerts reader make, in the wire's own spelling, and
// is the Go side's copy of tests/support/skift.rs. It does not import testing, because compare
// is part of a binary.
package skiftgraph

import (
	"encoding/json"
	"net/http"
	"path"
	"slices"
	"strconv"
	"strings"
	"sync"
)

// Node is one node of the graph.
type Node struct {
	Project string   `json:"project"`
	Number  string   `json:"number"`
	Title   string   `json:"title"`
	Status  string   `json:"status"`
	Labels  []string `json:"labels"`
}

// Call is one request: its method, such as ListNodes, and its JSON.
type Call struct {
	Method  string
	Request map[string]any
}

// Graph is the fake. The zero value is an empty graph that lists any project.
type Graph struct {
	// PageSize is the page size of a listing that asks for none. Zero is skift's 50.
	PageSize int
	// Strict answers not_found for the listing of a project that was not created and holds no
	// node, as the live service does.
	Strict bool

	mu       sync.Mutex
	projects map[string]bool
	archived map[string]bool
	broken   map[string]bool
	nodes    []Node
	calls    []Call
}

// Add puts a node in project, with these labels. Status is open, done or dropped.
func (g *Graph) Add(project, title, status string, labels ...string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.add(Node{Project: project, Title: title, Status: status, Labels: labels})
}

func (g *Graph) add(node Node) Node {
	number := 1
	for _, other := range g.nodes {
		if other.Project == node.Project {
			number++
		}
	}
	node.Number = strconv.Itoa(number)
	g.nodes = append(g.nodes, node)
	return node
}

// Close sets every node's status, as a person who completes (done) or drops (dropped) them does.
func (g *Graph) Close(status string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for i := range g.nodes {
		g.nodes[i].Status = status
	}
}

// Archive archives a project, so listing its nodes or filing one answers failed_precondition.
func (g *Graph) Archive(project string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.archived == nil {
		g.archived = map[string]bool{}
	}
	g.archived[project] = true
}

// Break makes the listing of one project answer unavailable.
func (g *Graph) Break(project string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.broken == nil {
		g.broken = map[string]bool{}
	}
	g.broken[project] = true
}

// Nodes are every node, in the order filed.
func (g *Graph) Nodes() []Node {
	g.mu.Lock()
	defer g.mu.Unlock()
	return slices.Clone(g.nodes)
}

// Calls are the requests so far.
func (g *Graph) Calls() []Call {
	g.mu.Lock()
	defer g.mu.Unlock()
	return slices.Clone(g.calls)
}

type filter struct {
	Projects  []string `json:"projects"`
	Labels    []string `json:"labels"`
	AnyLabels []string `json:"anyLabels"`
	Status    string   `json:"status"`
}

type request struct {
	Project   string `json:"project"`
	Slug      string `json:"slug"`
	Filter    filter `json:"filter"`
	PageSize  int    `json:"pageSize"`
	PageToken string `json:"pageToken"`
	Ops       []struct {
		CreateNode *struct {
			Title  string   `json:"title"`
			Labels []string `json:"labels"`
		} `json:"createNode"`
	} `json:"ops"`
}

// ServeHTTP answers one Connect call.
func (g *Graph) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var raw json.RawMessage
	var call Call
	var in request
	call.Method = path.Base(r.URL.Path)
	if json.NewDecoder(r.Body).Decode(&raw) != nil || json.Unmarshal(raw, &call.Request) != nil || json.Unmarshal(raw, &in) != nil {
		reply(w, http.StatusBadRequest, map[string]any{"code": "invalid_argument"})
		return
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	g.calls = append(g.calls, call)
	status, body := g.answer(call.Method, in)
	reply(w, status, body)
}

func reply(w http.ResponseWriter, status int, body map[string]any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func refused(status int, code string) (int, map[string]any) {
	return status, map[string]any{"code": code}
}

func (g *Graph) known(project string) bool {
	return g.projects[project] || slices.ContainsFunc(g.nodes, func(n Node) bool { return n.Project == project })
}

func (g *Graph) answer(method string, in request) (int, map[string]any) {
	archived := func(project string) bool { return g.archived[project] }
	switch method {
	case "GetProject":
		if !g.known(in.Project) {
			return refused(http.StatusNotFound, "not_found")
		}
		return http.StatusOK, map[string]any{"project": map[string]any{}}
	case "CreateProject":
		if g.projects == nil {
			g.projects = map[string]bool{}
		}
		g.projects[in.Slug] = true
		return http.StatusOK, map[string]any{"project": map[string]any{}}
	case "ListNodes":
		switch {
		case slices.ContainsFunc(in.Filter.Projects, archived):
			return refused(http.StatusBadRequest, "failed_precondition")
		case slices.ContainsFunc(in.Filter.Projects, func(p string) bool { return g.broken[p] }):
			return refused(http.StatusServiceUnavailable, "unavailable")
		case g.Strict && slices.ContainsFunc(in.Filter.Projects, func(p string) bool { return !g.known(p) }):
			return refused(http.StatusNotFound, "not_found")
		}
		return http.StatusOK, g.list(in)
	case "ApplyPatch":
		if archived(in.Project) {
			return refused(http.StatusBadRequest, "failed_precondition")
		}
		if len(in.Ops) != 1 || in.Ops[0].CreateNode == nil {
			return refused(http.StatusNotImplemented, "unimplemented")
		}
		made := in.Ops[0].CreateNode
		node := g.add(Node{Project: in.Project, Title: made.Title, Status: "open", Labels: made.Labels})
		return http.StatusOK, map[string]any{"nodes": []Node{node}}
	}
	return refused(http.StatusNotFound, "unimplemented")
}

// list is skift's NodeFilter for the fields the callers send, paged by offset.
func (g *Graph) list(in request) map[string]any {
	f := in.Filter
	status := strings.ToLower(strings.TrimPrefix(f.Status, "STATUS_"))
	var found []Node
	for _, n := range g.nodes {
		has := func(label string) bool { return slices.Contains(n.Labels, label) }
		lacks := func(label string) bool { return !has(label) }
		if slices.Contains(f.Projects, n.Project) && !slices.ContainsFunc(f.Labels, lacks) &&
			(len(f.AnyLabels) == 0 || slices.ContainsFunc(f.AnyLabels, has)) && (status == "" || n.Status == status) {
			found = append(found, n)
		}
	}
	size := in.PageSize
	if size == 0 {
		size = g.PageSize
	}
	if size == 0 {
		size = 50
	}
	from, _ := strconv.Atoi(in.PageToken)
	from = min(max(from, 0), len(found))
	to := min(from+size, len(found))
	next := ""
	if to < len(found) {
		next = strconv.Itoa(to)
	}
	return map[string]any{"nodes": found[from:to], "next_page_token": next}
}
