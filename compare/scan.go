package compare

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/ivy/almanac/github"
	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/skift"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/bugsink"
	"github.com/technicalpickles/brined-almanac/cutover"
	"github.com/technicalpickles/brined-almanac/hoststate"
	"github.com/technicalpickles/brined-almanac/internal/skiftgraph"
	"github.com/technicalpickles/brined-almanac/securityalerts"
)

// Scan is one scan by a workflow and what its findings came to.
type Scan struct {
	// Error is why the scan failed, which finds nothing.
	Error string  `json:"error,omitempty"`
	Found []Found `json:"found"`
	// Queued, Unchanged and Rejected are how backfill counted the findings.
	Queued    int   `json:"queued"`
	Unchanged int   `json:"unchanged"`
	Rejected  int   `json:"rejected"`
	Runs      []Run `json:"runs"`
}

// Found is one finding of a scan.
type Found struct {
	DeliveryID string `json:"delivery_id"`
	Kind       string `json:"kind"`
	// Key is the finding's run key, as [Side.Key] writes one.
	Key string `json:"key"`
	// Payload carries the event's text, so a report only ever names its fields.
	Payload map[string]any `json:"-"`
}

// scansDir is where the scan cases are, beside the event kinds: scan/<workflow>/<case>.json.
const scansDir = "scan"

// recordedScans is a scan case: the inputs of scans that run in turn, against one store.
// examples/compare-probe.rs reads the same file.
type recordedScans struct {
	// About is what the case shows, for a reader.
	About string `json:"about"`
	// Hosts is host-state's hosts.toml.
	Hosts string `json:"hosts"`
	// Repositories are the ones security-alerts watches.
	Repositories []string       `json:"repositories"`
	Scans        []recordedScan `json:"scans"`
}

type recordedScan struct {
	// Now is unset for bugsink-issues, which never reads the clock.
	Now time.Time `json:"now"`
	// Reports are host-state's report files, by host. One stays until a later scan replaces it.
	Reports map[string]json.RawMessage `json:"reports"`
	// Answers are what Bugsink or GitHub answers, by request target. Any other is a 404.
	Answers map[string]json.RawMessage `json:"answers"`
	// Open and Archived are the titles of skift's open nodes by project, and its archived
	// projects. With no Open, security-alerts runs as it does when tasks do not go to skift.
	Open     map[string][]string `json:"open"`
	Archived []string            `json:"archived"`
}

func (c Case) scans() (recordedScans, error) {
	text, err := c.Payload()
	if err != nil {
		return recordedScans{}, err
	}
	decoder := json.NewDecoder(strings.NewReader(string(text)))
	decoder.DisallowUnknownFields()
	var recorded recordedScans
	if err := decoder.Decode(&recorded); err != nil {
		return recordedScans{}, fmt.Errorf("%s: %w", c.Path, err)
	}
	return recorded, nil
}

// scripted is a workflow whose scan answers with finds, so Backfill ingests a scan that ran at a
// recorded time.
type scripted struct {
	workflow.Registered
	finds []workflow.Found
}

func (s *scripted) Scan(context.Context, *workflow.Scanner) ([]workflow.Found, error) {
	return s.finds, nil
}

// scanSide is what the Go side made of a scan case: each scan's findings, backfilled into one
// runtime and settled before the next scan.
func (g Golang) scanSide(ctx context.Context, c Case) (Side, error) {
	recorded, err := c.scans()
	if err != nil {
		return Side{}, err
	}
	at := slices.IndexFunc(g.workflows, func(w workflow.Registered) bool { return w.Name() == c.Kind })
	if at < 0 {
		return Side{}, fmt.Errorf("%s: there is no workflow %s", c.Path, c.Kind)
	}
	dir, err := os.MkdirTemp("", "compare-")
	if err != nil {
		return Side{}, err
	}
	defer func() { _ = os.RemoveAll(dir) }()

	script := &scripted{Registered: g.workflows[at]}
	rt, printed, err := g.runtime([]workflow.Registered{script})
	if err != nil {
		return Side{}, err
	}
	scan, err := g.scanner(script.Registered, recorded, dir)
	if err != nil {
		return Side{}, fmt.Errorf("%s: %w", c.Path, err)
	}
	side := Side{}
	for _, one := range recorded.Scans {
		out := Scan{Found: []Found{}}
		finds, err := scan(ctx, one)
		if err != nil {
			out.Error = err.Error()
			finds = nil
		}
		for _, f := range finds {
			found := Found{DeliveryID: f.DeliveryID, Kind: f.Kind, Key: g.key(f.Kind, f.Payload)}
			if err := json.Unmarshal(f.Payload, &found.Payload); err != nil {
				return Side{}, err
			}
			out.Found = append(out.Found, found)
		}
		script.finds = finds
		report, err := rt.Backfill(ctx, nil)
		if err != nil {
			return Side{}, err
		}
		out.Queued, out.Unchanged, out.Rejected = report.Queued, report.Unchanged, report.Rejected
		if out.Runs, err = settle(ctx, rt, printed); err != nil {
			return Side{}, err
		}
		side.Scans = append(side.Scans, out)
	}
	return side, nil
}

type scanFunc func(context.Context, recordedScan) ([]workflow.Found, error)

// scanner runs w's scan on recorded inputs.
func (g Golang) scanner(w workflow.Registered, recorded recordedScans, dir string) (scanFunc, error) {
	switch w.Name() {
	case "host-state":
		return hostStateScan(recorded, dir)
	case "security-alerts":
		return securityAlertsScan(recorded), nil
	case "bugsink-issues":
		return g.bugsinkIssuesScan(w, dir), nil
	}
	return nil, fmt.Errorf("compare cannot run a scan of %s", w.Name())
}

func hostStateScan(recorded recordedScans, dir string) (scanFunc, error) {
	hosts, err := hoststate.ParseHosts(recorded.Hosts)
	if err != nil {
		return nil, err
	}
	reports := &brine.HostReports{Dir: filepath.Join(dir, "reports"), Episodes: filepath.Join(dir, "episodes.json"), Live: true}
	if err := os.Mkdir(reports.Dir, 0o755); err != nil {
		return nil, err
	}
	return func(_ context.Context, scan recordedScan) ([]workflow.Found, error) {
		for host, report := range scan.Reports {
			if err := os.WriteFile(filepath.Join(reports.Dir, host+".json"), report, 0o644); err != nil {
				return nil, err
			}
		}
		return reports.Scan(hosts, scan.Now), nil
	}, nil
}

func securityAlertsScan(recorded recordedScans) scanFunc {
	return func(ctx context.Context, scan recordedScan) ([]workflow.Found, error) {
		origin, stop, err := serve(scan.Answers)
		if err != nil {
			return nil, err
		}
		defer stop()
		client := securityalerts.NewClient(origin, github.Token("token"))
		var open *skift.Client
		if scan.Open != nil {
			address, stop, err := listen(openGraph(scan))
			if err != nil {
				return nil, err
			}
			defer stop()
			open = skift.NewClient(address)
		}
		return brine.SecurityFindings(ctx, client, open, recorded.Repositories, func() time.Time { return scan.Now })
	}
}

// openGraph is the skift examples/compare-probe.rs fakes for a scan: its open nodes and its
// archived projects.
func openGraph(scan recordedScan) *skiftgraph.Graph {
	graph := &skiftgraph.Graph{}
	for project, titles := range scan.Open {
		for _, title := range titles {
			graph.Add(project, title, "open", "almanac")
		}
	}
	for _, project := range scan.Archived {
		graph.Archive(project)
	}
	return graph
}

// bugsinkHost is what a link to the fake Bugsink is written as, since its port changes on every run.
const bugsinkHost = "http://bugsink.example"

func (g Golang) bugsinkIssuesScan(w workflow.Registered, dir string) scanFunc {
	return func(ctx context.Context, scan recordedScan) ([]workflow.Found, error) {
		origin, stop, err := serve(scan.Answers)
		if err != nil {
			return nil, err
		}
		defer stop()
		plain := func(text string) string { return strings.ReplaceAll(text, origin, bugsinkHost) }
		dsn, err := bugsink.ParseDsn(strings.Replace(origin, "http://", "http://0123abcd@", 1) + "/7")
		if err != nil {
			return nil, err
		}
		set := g.providers.Clone()
		set = providers.Provide(set, brine.Transcripts{Dir: dir})
		set = providers.Provide(set, brine.BugsinkReader{Reading: &brine.Reading{Bugsink: cutover.NewBugsink(dsn, "token"), Live: true}})
		finds, err := w.Scan(ctx, workflow.NewScanner(set))
		if err != nil {
			return nil, errors.New(plain(err.Error()))
		}
		for i := range finds {
			finds[i].Payload = json.RawMessage(plain(string(finds[i].Payload)))
		}
		return finds, nil
	}
}

// serve is an API on loopback that answers each request target with its recorded JSON.
func serve(answers map[string]json.RawMessage) (origin string, stop func(), err error) {
	return listen(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		answer, ok := answers[r.URL.RequestURI()]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(answer)
	}))
}

// listen serves handler on loopback until stop.
func listen(handler http.Handler) (origin string, stop func(), err error) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return "", nil, err
	}
	server := &http.Server{Handler: handler}
	go func() { _ = server.Serve(listener) }()
	return "http://" + listener.Addr().String(), func() { _ = server.Close() }, nil
}

// scanLine starts the line that ends each scan examples/compare-probe.rs prints. What the
// LogTracker printed for that scan comes before it.
const scanLine = "SCAN "

// parseScans reads what the probe printed for a scan case.
func parseScans(text []byte) (Side, error) {
	side := Side{}
	var printed strings.Builder
	for line := range strings.Lines(string(text)) {
		rest, ok := strings.CutPrefix(line, scanLine)
		if !ok {
			printed.WriteString(line)
			continue
		}
		var s struct {
			Error string `json:"error"`
			Found []struct {
				DeliveryID string         `json:"delivery_id"`
				Kind       string         `json:"kind"`
				Key        string         `json:"key"`
				Payload    map[string]any `json:"payload"`
			} `json:"found"`
			Queued    int      `json:"queued"`
			Unchanged int      `json:"unchanged"`
			Rejected  int      `json:"rejected"`
			Outcomes  []string `json:"outcomes"`
		}
		if err := json.Unmarshal([]byte(rest), &s); err != nil {
			return Side{}, fmt.Errorf("the Rust probe's scan is not JSON: %w", err)
		}
		runs, err := parseRuns(printed.String(), s.Outcomes)
		if err != nil {
			return Side{}, err
		}
		printed.Reset()
		scan := Scan{Error: s.Error, Found: []Found{}, Queued: s.Queued, Unchanged: s.Unchanged, Rejected: s.Rejected, Runs: runs}
		for _, f := range s.Found {
			scan.Found = append(scan.Found, Found(f))
		}
		side.Scans = append(side.Scans, scan)
	}
	if len(side.Scans) == 0 || printed.Len() > 0 {
		return Side{}, errors.New("the Rust probe's output does not end in a scan")
	}
	return side, nil
}

// scanDifferences are what the sides disagree on in one scan. Findings are paired by delivery id,
// which carries no event text, and one that only one side has is a line of its own.
func scanDifferences(rust, golang Scan) []string {
	var out []string
	if rust.Error != golang.Error {
		out = append(out, fmt.Sprintf("error: rust %s, go %s", shown(rust.Error), shown(golang.Error)))
	}
	has := func(found []Found, id string) bool {
		return slices.ContainsFunc(found, func(f Found) bool { return f.DeliveryID == id })
	}
	var rustBoth, goBoth []Found
	for _, f := range rust.Found {
		if has(golang.Found, f.DeliveryID) {
			rustBoth = append(rustBoth, f)
		} else {
			out = append(out, fmt.Sprintf("found: rust only %q", f.DeliveryID))
		}
	}
	for _, f := range golang.Found {
		if has(rust.Found, f.DeliveryID) {
			goBoth = append(goBoth, f)
		} else {
			out = append(out, fmt.Sprintf("found: go only %q", f.DeliveryID))
		}
	}
	if len(rustBoth) != len(goBoth) {
		return append(out, fmt.Sprintf("found: a delivery id repeats (rust %d, go %d)", len(rust.Found), len(golang.Found)))
	}
	for i, r := range rustBoth {
		g := goBoth[i]
		if r.DeliveryID != g.DeliveryID {
			out = append(out, fmt.Sprintf("found in another order: rust %q, go %q", r.DeliveryID, g.DeliveryID))
			break
		}
		at := fmt.Sprintf("finding %q ", r.DeliveryID)
		if r.Kind != g.Kind {
			out = append(out, fmt.Sprintf("%skind: rust %q, go %q", at, r.Kind, g.Kind))
		}
		if r.Key != g.Key {
			out = append(out, fmt.Sprintf("%srun key: rust %s, go %s", at, shown(r.Key), shown(g.Key)))
		}
		if fields := fieldsThatDiffer(r.Payload, g.Payload); len(fields) > 0 {
			out = append(out, fmt.Sprintf("%spayload: %s", at, strings.Join(fields, ", ")))
		}
	}
	// Findings only one side has already change the counts.
	paired := len(rustBoth) == len(rust.Found) && len(goBoth) == len(golang.Found)
	if r, g := counts(rust), counts(golang); paired && r != g {
		out = append(out, fmt.Sprintf("backfill: rust %s, go %s", r, g))
	}
	return append(out, runDifferences(rust.Runs, golang.Runs)...)
}

func counts(s Scan) string {
	return fmt.Sprintf("%d queued %d unchanged %d rejected", s.Queued, s.Unchanged, s.Rejected)
}

// fieldsThatDiffer names the payload fields the sides disagree on, never their values, which can
// be the event's text.
func fieldsThatDiffer(rust, golang map[string]any) []string {
	names := map[string]string{}
	for name, value := range rust {
		other, ok := golang[name]
		switch {
		case !ok:
			names[name] = name + " is rust only"
		case !reflect.DeepEqual(value, other):
			names[name] = name + " differs"
		}
	}
	for name := range golang {
		if _, ok := rust[name]; !ok {
			names[name] = name + " is go only"
		}
	}
	var out []string
	for _, line := range names {
		out = append(out, line)
	}
	slices.Sort(out)
	return out
}

func scansSummary(scans []Scan) string {
	found, runs := 0, 0
	for _, s := range scans {
		found += len(s.Found)
		runs += len(s.Runs)
	}
	return fmt.Sprintf("%d scan(s), %d finding(s), %d run(s)", len(scans), found, runs)
}
