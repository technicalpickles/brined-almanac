package brine

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/ivy/almanac/hostile"
	"github.com/ivy/almanac/vocab"
	"github.com/ivy/almanac/wire"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/hoststate"
	"github.com/technicalpickles/brined-almanac/routing"
)

// ReportsEnv names the directory host state reports are read from, and EpisodesEnv the file the
// outages are kept in, DefaultEpisodes when unset.
const (
	ReportsEnv      = "HOST_STATE_REPORTS"
	EpisodesEnv     = "HOST_STATE_EPISODES"
	DefaultEpisodes = "/var/lib/brined-almanac/host-state/episodes.json"
)

// HostReports is the reports directory, empty to skip scanning, and the file the outages are kept
// in, plus when this process last scanned and the outages it saw. It is always provided, because
// start-up checks a scan's providers.
type HostReports struct {
	Dir      string
	Episodes string
	// Live is false for a dry run, which reads the episodes file and never writes it.
	Live bool

	mu       sync.Mutex
	previous *time.Time
	// nil until the first scan reads the episodes file.
	episodes *hoststate.Episodes
	// file is the episodes file as this process last read or wrote it, nil before either.
	file []byte
}

// HostReportsFrom reads ReportsEnv and EpisodesEnv through getenv. An empty value is unset.
func HostReportsFrom(getenv func(string) string, live bool) *HostReports {
	episodes := getenv(EpisodesEnv)
	if episodes == "" {
		episodes = DefaultEpisodes
	}
	return &HostReports{Dir: getenv(ReportsEnv), Episodes: episodes, Live: live}
}

// refresh is the outages to scan with. A file that differs from the one this process last read or
// wrote is another live run's save (a backfill beside the daemon), so it replaces what this
// process remembers. Any other file, including a stale one this process failed to replace, leaves
// the memory alone. On the first scan a file that is missing, unreadable or garbled starts empty
// and says so, since the cost is one more filing of an outage that was already open, never a lost
// one.
func (r *HostReports) refresh() *hoststate.Episodes {
	var why string
	data, err := os.ReadFile(r.Episodes)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		why = fmt.Sprintf("there is no episodes file at %s yet", r.Episodes)
	case err != nil:
		why = fmt.Sprintf("the episodes file is unusable (reading %s: %v)", r.Episodes, err)
	case r.file != nil && bytes.Equal(data, r.file):
	default:
		r.file = data
		episodes, err := hoststate.ParseEpisodes(r.Episodes, data)
		if err != nil {
			why = fmt.Sprintf("the episodes file is unusable (%v)", err)
		} else {
			r.episodes = episodes
		}
	}
	if r.episodes == nil {
		fmt.Fprintf(os.Stderr, "host-state: %s, so this run remembers no outage; one that was already filed may file once more\n", why)
		r.episodes = &hoststate.Episodes{}
	}
	return r.episodes
}

// Scan is one scan at now, as ScanFindings with this process's previous scan and outages, or
// nothing when Dir is empty. Each scan first takes up another live run's save of the episodes
// file, and a live scan writes it back. A failed write still returns every finding.
func (r *HostReports) Scan(hosts hoststate.Hosts, now time.Time) []workflow.Found {
	r.mu.Lock()
	defer r.mu.Unlock()
	previous := r.previous
	r.previous = &now
	if r.Dir == "" {
		return nil
	}
	found := ScanFindings(hosts, r.Dir, now, previous, r.refresh())
	if r.Live {
		data, err := r.episodes.Save(r.Episodes)
		if err != nil {
			fmt.Fprintf(os.Stderr, "host-state: cannot save the episodes (%v); after a restart an open outage may file once more\n", err)
		} else {
			r.file = data
		}
	}
	return found
}

// FindingKind is whether a finding is a failing check, a host gone quiet, or the end of either: a
// check back to ok, or a host reporting again.
type FindingKind struct {
	hostile.Closed
	name string
}

var (
	KindCheck     = FindingKind{name: "check"}
	KindStale     = FindingKind{name: "stale"}
	KindRecovered = FindingKind{name: "recovered"}
	KindResumed   = FindingKind{name: "resumed"}
)

func (k FindingKind) String() string { return k.name }

func (k FindingKind) MarshalText() ([]byte, error) { return []byte(k.name), nil }

// UnmarshalJSON refuses any kind but the four above, so the payload is malformed at /kind.
func (k *FindingKind) UnmarshalJSON(data []byte) error {
	var name string
	if err := json.Unmarshal(data, &name); err != nil {
		return err
	}
	switch name {
	case KindCheck.name:
		*k = KindCheck
	case KindStale.name:
		*k = KindStale
	case KindRecovered.name:
		*k = KindRecovered
	case KindResumed.name:
		*k = KindResumed
	default:
		return errors.New("not a finding kind")
	}
	return nil
}

// HostFinding is one host-state finding. Body is a check's output line, which the host wrote,
// so it stays hostile. Since is YYYY-MM-DDTHH:MMZ, and a stale finding may have none. Outage is
// <host>.<check> or <host>.stale, the same for every outage of one check, so a recovery can close
// what each of them filed.
type HostFinding struct {
	Type    FindingKind        `json:"kind"`
	Project hostile.Slug       `json:"project"`
	Subject hostile.Slug       `json:"subject"`
	Outage  hostile.Slug       `json:"outage"`
	Host    hostile.Slug       `json:"host"`
	Check   *hostile.Slug      `json:"check"`
	Status  *hostile.Slug      `json:"status"`
	Since   *hostile.Slug      `json:"since"`
	Body    hostile.Of[string] `json:"body"`
}

func (HostFinding) Kind() string        { return "host.state.finding" }
func (HostFinding) AlsoKinds() []string { return nil }

// Parse requires a check on a check or recovered finding and refuses one on the others, requires
// status and since on all but a stale finding, and a status of ok on a recovered or resumed one. The
// project must be a taskwarrior project, and a since, when present, must split at T. Rust's parse
// has the same rules.
func (e *HostFinding) Parse(p *wire.Payload) {
	e.Type = wire.Member[FindingKind](p, "/kind")
	e.Project = wire.Field[hostile.Slug](p, "/project")
	_ = wire.Field[taskProject](p, "/project")
	if e.Type == KindCheck || e.Type == KindRecovered {
		check := wire.Field[hostile.Slug](p, "/check")
		e.Check = &check
	} else {
		_ = wire.OptionalField[absent](p, "/check")
	}
	if e.Type != KindStale {
		status := wire.Field[hostile.Slug](p, "/status")
		since := wire.Field[hostile.Slug](p, "/since")
		if e.Type != KindCheck {
			_ = wire.Field[statusOK](p, "/status")
		}
		_ = wire.Field[splitsAtT](p, "/since")
		e.Status, e.Since = &status, &since
	} else {
		e.Status = wire.OptionalField[hostile.Slug](p, "/status")
		e.Since = wire.OptionalField[hostile.Slug](p, "/since")
		_ = wire.OptionalField[splitsAtT](p, "/since")
	}
	e.Subject = wire.Field[hostile.Slug](p, "/subject")
	e.Outage = wire.Field[hostile.Slug](p, "/outage")
	e.Host = wire.Field[hostile.Slug](p, "/host")
	e.Body = p.Text("/body")
}

// absent decodes nothing, so an optional field of it refuses any value but null.
type absent bool

func (*absent) UnmarshalJSON([]byte) error { return errors.New("not allowed here") }

// statusOK decodes only "ok".
type statusOK bool

func (v *statusOK) UnmarshalJSON(raw []byte) error {
	var status string
	if err := json.Unmarshal(raw, &status); err != nil || status != hoststate.StatusOK.String() {
		return errors.New("not ok")
	}
	*v = true
	return nil
}

// taskProject decodes only a slug that is a taskwarrior project, so a parser can refuse any
// other.
type taskProject bool

func (v *taskProject) UnmarshalJSON(raw []byte) error {
	var slug hostile.Slug
	if err := json.Unmarshal(raw, &slug); err != nil {
		return errors.New("not a slug")
	}
	if _, err := routing.ParseProject(slug.String()); err != nil {
		return errors.New("not a taskwarrior project")
	}
	*v = true
	return nil
}

// splitsAtT decodes only a slug that splits at T into two slugs, so Parse can refuse any other.
type splitsAtT bool

func (v *splitsAtT) UnmarshalJSON(raw []byte) error {
	var slug hostile.Slug
	if err := json.Unmarshal(raw, &slug); err != nil {
		return errors.New("not a slug")
	}
	if _, err := splitSince(slug); err != nil {
		return errors.New("does not split at T")
	}
	*v = true
	return nil
}

// Since is a finding's since split for a title: 2026-11-10 and 14:50Z.
type Since struct {
	Date hostile.Slug `json:"date"`
	Time hostile.Slug `json:"time"`
}

// Filing is where a finding files and when it started.
type Filing struct {
	Target hostile.Slug `json:"target"`
	Since  *Since       `json:"since"`
}

func splitSince(since hostile.Slug) (Since, error) {
	date, clock, ok := strings.Cut(since.String(), "T")
	if !ok {
		return Since{}, errors.New("since has no T")
	}
	d, err := hostile.ParseSlug(date)
	if err != nil {
		return Since{}, fmt.Errorf("since's date: %w", err)
	}
	t, err := hostile.ParseSlug(clock)
	if err != nil {
		return Since{}, fmt.Errorf("since's time: %w", err)
	}
	return Since{Date: d, Time: t}, nil
}

// FilingOf is the filing for a finding, refused when its project is not a taskwarrior project or
// its since does not split at T.
func FilingOf(e HostFinding) (Filing, error) {
	project, err := routing.ParseProject(e.Project.String())
	if err != nil {
		return Filing{}, err
	}
	target, err := hostile.ParseSlug(project.Target())
	if err != nil {
		return Filing{}, fmt.Errorf("target for %s: %w", project, err)
	}
	filing := Filing{Target: target}
	if e.Since != nil {
		since, err := splitSince(*e.Since)
		if err != nil {
			return Filing{}, err
		}
		filing.Since = &since
	}
	return filing, nil
}

func fileFinding(_ context.Context, _ workflow.Lookup, e HostFinding) (Filing, error) {
	return FilingOf(e)
}

func isCheck(e HostFinding) bool     { return e.Type == KindCheck }
func isRecovered(e HostFinding) bool { return e.Type == KindRecovered }
func isResumed(e HostFinding) bool   { return e.Type == KindResumed }
func hasSince(e HostFinding) bool    { return e.Since != nil }

var (
	HostStateFinding = vocab.Event[HostFinding](Vocabulary, "brine.host_finding",
		"a host check has been failing or is ok again, or a host's report stopped arriving or is back")
	FileFinding = vocab.Observer(Vocabulary, "brine.file_finding",
		"the project a host finding files to, and when it started", fileFinding)
	IsCheck = vocab.Predicate(Vocabulary, "brine.is_check",
		"the finding is a failing check", isCheck)
	IsRecovered = vocab.Predicate(Vocabulary, "brine.is_recovered",
		"the finding is a check that has been ok for an hour", isRecovered)
	IsResumed = vocab.Predicate(Vocabulary, "brine.is_resumed",
		"the finding is a host whose reports have been current for an hour", isResumed)
	HasSince = vocab.Predicate(Vocabulary, "brine.has_since",
		"the finding says when it started", hasSince)
	ScanHostState = vocab.Scan(Vocabulary, "brine.host_state",
		"host checks failing long enough to file, hosts whose reports stopped, and the recovery of either",
		timed("host-state", scanHostState), needsHosts, needsHostReports)
)

func scanHostState(_ context.Context, scanner *workflow.Scanner) ([]workflow.Found, error) {
	now := time.Now().UTC()
	reports, err := workflow.Get[*HostReports](scanner)
	if err != nil {
		return nil, err
	}
	if reports.Dir == "" {
		fmt.Fprintf(os.Stderr, "host-state: %s is not set, skipping\n", ReportsEnv)
		return nil, nil
	}
	hosts, err := workflow.Get[hoststate.Hosts](scanner)
	if err != nil {
		return nil, err
	}
	return reports.Scan(hosts, now), nil
}

// ScanFindings is one event per due finding, its delivery ID the finding's key, one per check back
// to ok for longer than the hold, and one per host whose reports have been current for longer than
// it. A file in dir that no declared host owns is logged and files nothing. previous is when this
// process last scanned.
func ScanFindings(hosts hoststate.Hosts, dir string, now time.Time, previous *time.Time, episodes *hoststate.Episodes) []workflow.Found {
	trusted := hoststate.ScanGapIsTrusted(previous, now)
	var out []workflow.Found
	for _, host := range hosts.All() {
		read := hoststate.ReadHost(dir, host)
		if invalid, ok := read.(hoststate.ReadInvalid); ok {
			fmt.Fprintf(os.Stderr, "host-state: %s\n", invalid.Error)
		}
		if !trusted && hoststate.IsOldReport(read, now) {
			fmt.Fprintf(os.Stderr, "host-state: %s's report is over 30 minutes old, but %s; not filing it as stale until the next scan\n", host.Name, untrustedGap(previous, now))
		}
		found := hoststate.Candidates(host, read, now, trusted)
		episodes.ContinueOutages(found, now)
		for _, finding := range found {
			if finding.IsDue(now) {
				out = append(out, workflow.Scanned[HostFinding](finding.Key(), payloadOf(host, finding)))
			}
		}
		for _, check := range hoststate.Recovered(read, now) {
			if !episodes.Holds(host.Name, check.Name, now) {
				out = append(out, ending(host, KindRecovered, check.Name, check.Since))
			}
		}
		if since, ok := episodes.Resumed(host.Name, read, now); ok {
			out = append(out, ending(host, KindResumed, staleCheck, since))
		}
	}
	if entries, err := os.ReadDir(dir); err == nil {
		for _, entry := range entries {
			if !declared(hosts, entry.Name()) {
				fmt.Fprintf(os.Stderr, "host-state: %s is not a declared host's report, ignoring\n", entry.Name())
			}
		}
	}
	return out
}

func untrustedGap(previous *time.Time, now time.Time) string {
	switch {
	case previous == nil:
		return "this is the first scan since almanac started"
	case previous.After(now):
		return fmt.Sprintf("the previous scan at %s is later than now", hoststate.IsoMinute(*previous))
	default:
		return fmt.Sprintf("the previous scan was at %s, so the host likely slept", hoststate.IsoMinute(*previous))
	}
}

func declared(hosts hoststate.Hosts, file string) bool {
	for _, h := range hosts.All() {
		if file == h.Name+".json" {
			return true
		}
	}
	return false
}

// staleCheck stands where a check's name would in the key of a host's stale outage. No check can
// have the name.
const staleCheck = "stale"

func outageOf(host hoststate.Host, check string) string { return host.Name + "." + check }

// ending is the event that an outage of check is over: ok since then, for longer than the hold.
func ending(host hoststate.Host, kind FindingKind, check string, since time.Time) workflow.Found {
	at := hoststate.IsoMinute(since)
	id := fmt.Sprintf("%s/%s/ok/%s", host.Name, check, at)
	payload := map[string]any{
		"kind":    kind.String(),
		"project": host.Project.String(),
		"subject": strings.ReplaceAll(id, "/", "."),
		"outage":  outageOf(host, check),
		"host":    host.Name,
		"check":   nil,
		"status":  hoststate.StatusOK.String(),
		"since":   at,
		"body":    "",
	}
	if kind == KindRecovered {
		payload["check"] = check
	}
	return workflow.Scanned[HostFinding](id, encoded(payload))
}

func payloadOf(host hoststate.Host, finding hoststate.Finding) json.RawMessage {
	payload := map[string]any{
		"kind":    "stale",
		"project": host.Project.String(),
		"subject": strings.ReplaceAll(finding.Key(), "/", "."),
		"outage":  outageOf(host, staleCheck),
		"host":    host.Name,
		"check":   nil,
		"status":  nil,
		"since":   nil,
		"body":    finding.Body(),
	}
	switch f := finding.(type) {
	case *hoststate.CheckFinding:
		payload["kind"] = "check"
		payload["check"] = f.Check
		payload["outage"] = outageOf(host, f.Check)
		payload["status"] = f.Status.String()
		payload["since"] = hoststate.IsoMinute(f.Since)
	case *hoststate.StaleFinding:
		payload["since"] = hoststate.IsoMinute(f.Since)
	}
	return encoded(payload)
}

func encoded(payload map[string]any) json.RawMessage {
	out, err := json.Marshal(payload)
	if err != nil {
		panic(err)
	}
	return out
}
