package securityalerts

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"github.com/ivy/almanac/hostile"
	"github.com/ivy/almanac/skift"
)

// nodeLabel is the label every node almanac files carries.
const nodeLabel = "almanac"

// titlePrefix starts every security-alerts title. The titles themselves are written by the
// model in brine/securityalerts, and the scan finds an open task by reading them back here, so
// keep the two together.
const titlePrefix = "security-alerts: "

// overdueSubject is the repository an overdue title names, or false for any other title.
func overdueSubject(title string) (string, bool) {
	rest, ok := strings.CutPrefix(title, titlePrefix)
	if !ok {
		return "", false
	}
	count, rest, ok := strings.Cut(rest, " ")
	if !ok || count == "" || strings.Trim(count, "0123456789") != "" {
		return "", false
	}
	rest, ok = strings.CutPrefix(rest, "overdue on ")
	if !ok {
		return "", false
	}
	subject, counts, ok := strings.Cut(rest, " (")
	named := subject != "" && !strings.ContainsFunc(subject, unicode.IsSpace)
	return subject, ok && named && strings.HasSuffix(counts, ")")
}

// isCoverageTitle says whether title is the coverage task's, for any number of repositories.
func isCoverageTitle(title string) bool {
	rest, ok := strings.CutPrefix(title, titlePrefix+"alerts are off on ")
	if !ok {
		return false
	}
	text, noun, _ := strings.Cut(rest, " ")
	count, err := strconv.ParseUint(text, 10, 64)
	if err != nil || text != strconv.FormatUint(count, 10) {
		return false
	}
	if count == 1 {
		return noun == "repository"
	}
	return noun == "repositories"
}

// openNodes are the open almanac nodes of a project. There are none in a project skift has never
// heard of, since the tracker creates it on the first filing. archived means skift takes no node
// there: it refuses a listing that names an archived project. Any other failure, on any page,
// fails the read, so a caller never takes a half-read list for the whole one.
func openNodes(ctx context.Context, client *skift.Client, project string) (nodes []hostile.Of[json.RawMessage], archived bool, err error) {
	filter := skift.NodeFilter{Projects: []string{project}, Labels: []string{nodeLabel}, Status: skift.Open}
	nodes, err = client.Nodes(ctx, filter, skift.Summary)
	var refusal *skift.Refusal
	if errors.As(err, &refusal) {
		switch refusal.Code {
		case "not_found":
			return nil, false, nil
		// For a listing by project, archived is the only state skift gives this code for.
		case "failed_precondition":
			return nil, true, nil
		}
	}
	if err != nil {
		return nil, false, fmt.Errorf("listing the nodes of %s: %w", project, err)
	}
	return nodes, false, nil
}

// title is a node's title, or empty, which names no task, when it has none that reads.
func title(node json.RawMessage) string {
	var n struct {
		Title string `json:"title"`
	}
	if json.Unmarshal(node, &n) != nil {
		return ""
	}
	return n.Title
}

// isOverdueTaskOf says whether a node is the overdue task of the repository zipped with it.
// hostile.Narrow takes only a declared function, so the name comes in beside the node.
func isOverdueTaskOf(p hostile.Pair[json.RawMessage, string]) bool {
	subject, ok := overdueSubject(title(p.First))
	return ok && subject == p.Second
}

func isCoverageTask(node json.RawMessage) bool { return isCoverageTitle(title(node)) }

// SkipFiled asks skift which findings are already open nodes, so a changed alert set does not
// file the same work again. Once the node is done or dropped, the next scan files the set as it
// stands, unless that same set was already filed earlier the same UTC day. Then the first scan
// of the next day files it. Findings says why.
//
// A repository whose nodes cannot be read moves to Failed, as a repository whose alerts cannot
// be read does, so it files nothing, holds the coverage task, and is logged with the rest. Only
// a repository with something overdue is checked, and coverage only when it would otherwise be
// filed.
//
// An archived project is a decision and not a failure, so it holds back only its own finding.
func (t *Tick) SkipFiled(ctx context.Context, client *skift.Client, today Day) {
	t.askedSkift = true
	t.held = map[string]bool{}
	reads := t.Reads
	t.Reads = nil
	for _, r := range reads {
		if len(Overdue(r.Read.alerts(), today)) == 0 {
			t.Reads = append(t.Reads, r)
			continue
		}
		// A name that is no project is reported by Findings, as it is without skift.
		project, err := projectOf(r.Name)
		if err != nil {
			t.Reads = append(t.Reads, r)
			continue
		}
		nodes, archived, err := openNodes(ctx, client, project)
		if err != nil {
			t.Failed = append(t.Failed, fmt.Errorf("%s: %w", r.Name, err))
			continue
		}
		if archived {
			t.Archived = append(t.Archived, fmt.Sprintf("%s has overdue alerts, but its skift project %s is archived", r.Name, project))
		}
		t.held[r.Name] = archived || slices.ContainsFunc(nodes, func(node hostile.Of[json.RawMessage]) bool {
			return hostile.Narrow(hostile.Zip(node, hostile.New(r.Name)), isOverdueTaskOf)
		})
		t.Reads = append(t.Reads, r)
	}
	if len(t.Failed) > 0 || coverageFinding(t.Reads) == nil {
		return
	}
	nodes, archived, err := openNodes(ctx, client, CoverageProject)
	if err != nil {
		t.Failed = append(t.Failed, fmt.Errorf("coverage: %w", err))
		return
	}
	if archived {
		t.Archived = append(t.Archived, "alerts are off somewhere, but the skift project "+CoverageProject+" is archived")
	}
	t.coverageHeld = archived || slices.ContainsFunc(nodes, func(node hostile.Of[json.RawMessage]) bool {
		return hostile.Narrow(node, isCoverageTask)
	})
}
