package brine_test

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/ivy/almanac/wire"
	"github.com/ivy/almanac/workflow"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/hoststate"
)

var now = time.Date(2026, 11, 10, 15, 0, 0, 0, time.UTC)

func critical(t *testing.T) string {
	t.Helper()
	data, err := os.ReadFile("../tests/fixtures/host_state/mac.json")
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func hosts(t *testing.T) hoststate.Hosts {
	t.Helper()
	h, err := hoststate.ParseHosts("[[host]]\nname = \"mac\"\nproject = \"brined-almanac\"\n")
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func dirWith(t *testing.T, files map[string]string) string {
	t.Helper()
	dir := t.TempDir()
	for name, text := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func ago(d time.Duration) *time.Time {
	t := now.Add(-d)
	return &t
}

func scan(t *testing.T, dir string) []workflow.Found {
	return scanAfter(t, dir, ago(15*time.Minute))
}

func scanAfter(t *testing.T, dir string, previous *time.Time) []workflow.Found {
	t.Helper()
	return brine.ScanFindings(hosts(t), dir, now, previous, &hoststate.Episodes{})
}

func field(t *testing.T, found workflow.Found, name string) any {
	t.Helper()
	var payload map[string]any
	if err := json.Unmarshal(found.Payload, &payload); err != nil {
		t.Fatal(err)
	}
	return payload[name]
}

func staleReport(t *testing.T) string {
	return strings.Replace(critical(t), `"generated_at": "2026-11-10T15:00:00Z"`, `"generated_at": "2026-11-10T14:29:00Z"`, 1)
}

func wantOne(t *testing.T, found []workflow.Found) workflow.Found {
	t.Helper()
	if len(found) != 1 {
		t.Fatalf("want one finding, got %d: %+v", len(found), found)
	}
	return found[0]
}

func firstEvent(t *testing.T) map[string]any {
	t.Helper()
	found := wantOne(t, scan(t, dirWith(t, map[string]string{"mac.json": critical(t)})))
	var payload map[string]any
	if err := json.Unmarshal(found.Payload, &payload); err != nil {
		t.Fatal(err)
	}
	return payload
}

func parse(t *testing.T, payload map[string]any) (brine.HostFinding, error) {
	t.Helper()
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatal(err)
	}
	return wire.Parse[brine.HostFinding](raw)
}

func wantMalformed(t *testing.T, payload map[string]any, pointer string) {
	t.Helper()
	_, err := parse(t, payload)
	var malformed *wire.Malformed
	if !errors.As(err, &malformed) || malformed.Pointer != pointer {
		t.Fatalf("want malformed at %s, got %v", pointer, err)
	}
}

func TestACriticalReportScansToOneEvent(t *testing.T) {
	found := wantOne(t, scan(t, dirWith(t, map[string]string{"mac.json": critical(t)})))
	if found.DeliveryID != "mac/gh-auth/2026-11-10T14:50Z" {
		t.Errorf("delivery ID %q", found.DeliveryID)
	}
	if found.Kind != "host.state.finding" {
		t.Errorf("kind %q", found.Kind)
	}
	if field(t, found, "kind") != "check" || field(t, found, "project") != "brined-almanac" {
		t.Errorf("payload %s", found.Payload)
	}
}

func TestAHealthyReportScansToNothing(t *testing.T) {
	healthy := strings.Replace(critical(t), `"status": 2`, `"status": 0`, 1)
	if found := scan(t, dirWith(t, map[string]string{"mac.json": healthy})); len(found) != 0 {
		t.Fatalf("%+v", found)
	}
}

func TestADeclaredHostWithNoFileScansToStale(t *testing.T) {
	found := wantOne(t, scan(t, dirWith(t, nil)))
	if found.DeliveryID != "mac/stale/2026-11-10T15:00Z" || field(t, found, "kind") != "stale" {
		t.Fatalf("%s %s", found.DeliveryID, found.Payload)
	}
}

func TestAnUndeclaredReportFilesNothing(t *testing.T) {
	lab := strings.Replace(critical(t), `"host": "mac"`, `"host": "lab"`, 1)
	found := wantOne(t, scan(t, dirWith(t, map[string]string{"mac.json": critical(t), "lab.json": lab})))
	if found.DeliveryID != "mac/gh-auth/2026-11-10T14:50Z" {
		t.Fatal(found.DeliveryID)
	}
}

func TestAReportNamingAnotherHostScansToOneStalePair(t *testing.T) {
	other := strings.Replace(critical(t), `"host": "mac"`, `"host": "lab"`, 1)
	found := wantOne(t, scan(t, dirWith(t, map[string]string{"mac.json": other})))
	if field(t, found, "kind") != "stale" || field(t, found, "host") != "mac" {
		t.Fatal(string(found.Payload))
	}
}

func TestTheEventParsesBack(t *testing.T) {
	event, err := parse(t, firstEvent(t))
	if err != nil {
		t.Fatal(err)
	}
	if event.Type != brine.KindCheck || event.Subject.String() != "mac.gh-auth.2026-11-10T14:50Z" ||
		event.Check.String() != "gh-auth" || event.Status.String() != "critical" || event.Since.String() != "2026-11-10T14:50Z" {
		t.Fatalf("%+v", event)
	}
}

func TestAPayloadWithAnotherKindIsMalformed(t *testing.T) {
	payload := firstEvent(t)
	payload["kind"] = "other"
	wantMalformed(t, payload, "/kind")
}

func TestAPayloadWithABadProjectIsMalformed(t *testing.T) {
	payload := firstEvent(t)
	payload["project"] = "Bad Name"
	wantMalformed(t, payload, "/project")
}

func TestACheckWithoutCheckStatusOrSinceIsMalformed(t *testing.T) {
	for _, name := range []string{"check", "status", "since"} {
		payload := firstEvent(t)
		delete(payload, name)
		wantMalformed(t, payload, "/"+name)
	}
}

func TestASinceThatIsNotASlugIsMalformed(t *testing.T) {
	payload := firstEvent(t)
	payload["since"] = "2026-11-10 14:50Z"
	wantMalformed(t, payload, "/since")
}

func TestAProjectThatIsASlugButNotATaskProjectIsMalformed(t *testing.T) {
	for _, kind := range []string{"check", "stale"} {
		payload := firstEvent(t)
		payload["kind"] = kind
		payload["project"] = "Bad"
		wantMalformed(t, payload, "/project")
	}
}

func TestASinceThatDoesNotSplitAtTIsMalformed(t *testing.T) {
	for _, kind := range []string{"check", "stale"} {
		for _, since := range []string{"T", "2026-11-10T", "T14:50Z", "2026-11-10"} {
			payload := firstEvent(t)
			payload["kind"] = kind
			if kind == "stale" {
				delete(payload, "check")
			}
			payload["since"] = since
			wantMalformed(t, payload, "/since")
		}
	}
}

func TestAStaleFindingWithoutSinceParses(t *testing.T) {
	payload := firstEvent(t)
	payload["kind"] = "stale"
	delete(payload, "check")
	delete(payload, "since")
	if event, err := parse(t, payload); err != nil || event.Since != nil {
		t.Fatalf("%+v %v", event, err)
	}
}

func TestTheFilingTargetsTheProjectAndSplitsTheSince(t *testing.T) {
	event, err := parse(t, firstEvent(t))
	if err != nil {
		t.Fatal(err)
	}
	filing, err := brine.FilingOf(event)
	if err != nil {
		t.Fatal(err)
	}
	if filing.Target.String() != "task:brined-almanac" || filing.Since.Date.String() != "2026-11-10" || filing.Since.Time.String() != "14:50Z" {
		t.Fatalf("%+v %+v", filing, filing.Since)
	}
}

func TestTheReportsDirIsEmptyWhenUnsetOrEmpty(t *testing.T) {
	unset := func(string) string { return "" }
	if dir := brine.HostReportsFrom(unset, true).Dir; dir != "" {
		t.Errorf("unset: %q", dir)
	}
	set := func(name string) string {
		if name == "HOST_STATE_REPORTS" {
			return "/host-state"
		}
		return ""
	}
	if dir := brine.HostReportsFrom(set, true).Dir; dir != "/host-state" {
		t.Errorf("set: %q", dir)
	}
}

func TestTheEpisodesFileDefaultsWhenUnsetOrEmpty(t *testing.T) {
	unset := brine.HostReportsFrom(func(string) string { return "" }, true)
	if unset.Episodes != "/var/lib/brined-almanac/host-state/episodes.json" || !unset.Live {
		t.Errorf("unset: %q %v", unset.Episodes, unset.Live)
	}
	set := brine.HostReportsFrom(func(name string) string {
		if name == "HOST_STATE_EPISODES" {
			return "/elsewhere/episodes.json"
		}
		return ""
	}, false)
	if set.Episodes != "/elsewhere/episodes.json" || set.Live {
		t.Errorf("set: %q %v", set.Episodes, set.Live)
	}
}

func TestAStaleReportWithNoPreviousScanFilesNothing(t *testing.T) {
	if found := scanAfter(t, dirWith(t, map[string]string{"mac.json": staleReport(t)}), nil); len(found) != 0 {
		t.Fatalf("%+v", found)
	}
}

func TestAStaleReportAfterAScanFifteenMinutesAgoFilesStaleOnly(t *testing.T) {
	found := wantOne(t, scanAfter(t, dirWith(t, map[string]string{"mac.json": staleReport(t)}), ago(15*time.Minute)))
	if found.DeliveryID != "mac/stale/2026-11-10T14:29Z" || field(t, found, "kind") != "stale" {
		t.Fatalf("%s %s", found.DeliveryID, found.Payload)
	}
}

func TestAStaleReportAfterATwentyOneMinuteGapFilesNothing(t *testing.T) {
	if found := scanAfter(t, dirWith(t, map[string]string{"mac.json": staleReport(t)}), ago(21*time.Minute)); len(found) != 0 {
		t.Fatalf("%+v", found)
	}
}

func TestAStaleReportAfterAScanLaterThanNowFilesNothing(t *testing.T) {
	if found := scanAfter(t, dirWith(t, map[string]string{"mac.json": staleReport(t)}), ago(-5*time.Minute)); len(found) != 0 {
		t.Fatalf("%+v", found)
	}
}

func TestAMissingReportFilesWithNoPreviousScan(t *testing.T) {
	if found := wantOne(t, scanAfter(t, dirWith(t, nil), nil)); found.DeliveryID != "mac/stale/2026-11-10T15:00Z" {
		t.Fatal(found.DeliveryID)
	}
}

func TestAnInvalidReportFilesWithNoPreviousScan(t *testing.T) {
	found := wantOne(t, scanAfter(t, dirWith(t, map[string]string{"mac.json": "{"}), nil))
	if field(t, found, "kind") != "stale" {
		t.Fatal(string(found.Payload))
	}
}

type truth struct {
	status  int
	invalid bool
	silent  bool
	missing bool
}

func status(s int) truth { return truth{status: s} }

type task struct {
	outage string
	open   bool
}

// tracked is what a replay did to the tracker: each task filed, and the minute of each recovery
// and resume.
type tracked struct {
	seen                map[string]bool
	tasks               []task
	recoveries, resumes []int
}

func (tr *tracked) filed() int { return len(tr.tasks) }

func (tr *tracked) open() int {
	n := 0
	for _, task := range tr.tasks {
		if task.open {
			n++
		}
	}
	return n
}

// deliver is one delivery as almanac would handle it: a duplicate does nothing, a finding files,
// and a recovery or a resume closes every open task its outage filed.
func (tr *tracked) deliver(t *testing.T, found workflow.Found, minute int) {
	t.Helper()
	if tr.seen[found.DeliveryID] {
		return
	}
	tr.seen[found.DeliveryID] = true
	outage := field(t, found, "outage").(string)
	switch field(t, found, "kind") {
	case "recovered":
		tr.recoveries = append(tr.recoveries, minute)
	case "resumed":
		tr.resumes = append(tr.resumes, minute)
	default:
		tr.tasks = append(tr.tasks, task{outage, true})
		return
	}
	for i := range tr.tasks {
		if tr.tasks[i].outage == outage {
			tr.tasks[i].open = false
		}
	}
}

func (tr *tracked) want(t *testing.T, filed, open int) {
	t.Helper()
	if tr.filed() != filed || tr.open() != open {
		t.Fatalf("filed %d and left %d open, want %d and %d: %+v", tr.filed(), tr.open(), filed, open, tr)
	}
}

// tasksFiled replays minutes of a host whose one check follows at, with the collector writing
// every 5 minutes as checks/collect does and a scan every 15, and counts the tasks filed.
func tasksFiled(t *testing.T, minutes int, at func(m int) truth) int {
	t.Helper()
	return replay(t, minutes, at).filed()
}

// replay is tasksFiled with almanac restarting at each minute in restarts. A restart keeps only
// what the episodes file holds.
func replay(t *testing.T, minutes int, at func(m int) truth, restarts ...int) *tracked {
	t.Helper()
	start := time.Date(2026, 11, 11, 8, 0, 0, 0, time.UTC)
	dir := t.TempDir()
	path := filepath.Join(dir, "mac.json")
	state := filepath.Join(t.TempDir(), "episodes.json")
	var last *struct {
		status int
		since  time.Time
	}
	reports := &brine.HostReports{Dir: dir, Episodes: state, Live: true}
	tr := &tracked{seen: map[string]bool{}}
	for m := range minutes {
		at_ := start.Add(time.Duration(m) * time.Minute)
		if slices.Contains(restarts, m) {
			reports = &brine.HostReports{Dir: dir, Episodes: state, Live: true}
		}
		if m%5 == 0 {
			switch truth := at(m); {
			case truth.invalid:
				if err := os.WriteFile(path, []byte("{"), 0o644); err != nil {
					t.Fatal(err)
				}
				if err := os.Chtimes(path, at_, at_); err != nil {
					t.Fatal(err)
				}
			case truth.silent:
			case truth.missing:
				if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
					t.Fatal(err)
				}
			default:
				since := at_
				if last != nil && last.status == truth.status {
					since = last.since
				}
				last = &struct {
					status int
					since  time.Time
				}{truth.status, since}
				report := fmt.Sprintf(`{"host":"mac","generated_at":%q,"interval_seconds":300,"checks":[{"name":"c","status":%d,"since":%q,"output":""}]}`,
					at_.Format(time.RFC3339), truth.status, since.Format(time.RFC3339))
				if err := os.WriteFile(path, []byte(report), 0o644); err != nil {
					t.Fatal(err)
				}
			}
		}
		if m%15 == 7 && m > 15 {
			for _, found := range reports.Scan(hosts(t), at_) {
				tr.deliver(t, found, m)
			}
		}
	}
	return tr
}

func within(m, from, to int) bool { return m >= from && m < to }

func TestASecondOutageTheSameDayFilesAgain(t *testing.T) {
	got := tasksFiled(t, 600, func(m int) truth {
		if within(m, 60, 110) || within(m, 240, 300) {
			return status(2)
		}
		return status(0)
	})
	if got != 2 {
		t.Fatal(got)
	}
}

func TestAnOutageAcrossMidnightFilesOnce(t *testing.T) {
	got := tasksFiled(t, 60*40, func(m int) truth {
		if within(m, 60, 60*37) {
			return status(2)
		}
		return status(0)
	})
	if got != 1 {
		t.Fatal(got)
	}
}

func TestACheckFlappingInsideTheHoldFilesOnce(t *testing.T) {
	got := tasksFiled(t, 540, func(m int) truth {
		if m >= 30 && m%40 < 30 {
			return status(2)
		}
		return status(0)
	})
	if got != 1 {
		t.Fatal(got)
	}
}

func TestACheckWobblingBetweenCriticalAndUnknownFilesOnce(t *testing.T) {
	got := tasksFiled(t, 240, func(m int) truth {
		switch {
		case m < 30:
			return status(0)
		case (m/5)%2 == 0:
			return status(2)
		default:
			return status(3)
		}
	})
	if got != 1 {
		t.Fatal(got)
	}
}

func TestACheckFlappingFasterThanTheThresholdFilesOnce(t *testing.T) {
	got := tasksFiled(t, 420, func(m int) truth {
		if m >= 30 && (m/5)%2 == 0 {
			return status(2)
		}
		return status(0)
	})
	if got != 1 {
		t.Fatal(got)
	}
}

func TestACheckHoveringBetweenWarningAndCriticalFilesCritical(t *testing.T) {
	got := tasksFiled(t, 240, func(m int) truth {
		switch {
		case m < 30:
			return status(0)
		case (m/20)%2 == 0:
			return status(1)
		default:
			return status(2)
		}
	})
	if got != 1 {
		t.Fatal(got)
	}
}

func TestAWarningThatTurnsCriticalFilesBoth(t *testing.T) {
	got := tasksFiled(t, 60*34, func(m int) truth {
		switch {
		case m < 60:
			return status(0)
		case m < 60*31:
			return status(1)
		default:
			return status(2)
		}
	})
	if got != 2 {
		t.Fatal(got)
	}
}

func TestAnUnreadableReportRewrittenEveryRunFilesOnce(t *testing.T) {
	got := tasksFiled(t, 240, func(m int) truth {
		if within(m, 30, 210) {
			return truth{invalid: true}
		}
		return status(0)
	})
	if got != 1 {
		t.Fatal(got)
	}
}

func TestACollectorThatStopsTwiceInADayFilesTwice(t *testing.T) {
	got := tasksFiled(t, 480, func(m int) truth {
		if within(m, 60, 120) || within(m, 240, 300) {
			return truth{silent: true}
		}
		return status(0)
	})
	if got != 2 {
		t.Fatal(got)
	}
}

func TestAReportFileMissingForHoursFilesOnce(t *testing.T) {
	got := tasksFiled(t, 300, func(m int) truth {
		if within(m, 60, 240) {
			return truth{missing: true}
		}
		return status(0)
	})
	if got != 1 {
		t.Fatal(got)
	}
}

func TestAReportFileMissingTwiceInADayFilesTwice(t *testing.T) {
	got := tasksFiled(t, 480, func(m int) truth {
		if within(m, 60, 120) || within(m, 240, 300) {
			return truth{missing: true}
		}
		return status(0)
	})
	if got != 2 {
		t.Fatal(got)
	}
}

func TestAReportFileMissingAcrossARestartFilesOnce(t *testing.T) {
	start := time.Date(2026, 11, 11, 8, 0, 0, 0, time.UTC)
	dir := t.TempDir()
	state := filepath.Join(t.TempDir(), "episodes.json")
	filed := map[string]bool{}
	reports := &brine.HostReports{Dir: dir, Episodes: state, Live: true}
	for m := 67; m < 240; m += 15 {
		if m == 157 {
			reports = &brine.HostReports{Dir: dir, Episodes: state, Live: true} // almanac restarts
		}
		at := start.Add(time.Duration(m) * time.Minute)
		for _, found := range reports.Scan(hosts(t), at) {
			filed[found.DeliveryID] = true
		}
	}
	if len(filed) != 1 {
		t.Fatal(filed)
	}
}

func TestAReportFileMissingAcrossALongScanGapFilesOnce(t *testing.T) {
	dir := t.TempDir()
	filed := map[string]bool{}
	episodes := &hoststate.Episodes{}
	first := time.Date(2026, 11, 11, 8, 0, 0, 0, time.UTC)
	before := first.Add(-15 * time.Minute)
	for _, found := range brine.ScanFindings(hosts(t), dir, first, &before, episodes) {
		filed[found.DeliveryID] = true
	}
	for _, found := range brine.ScanFindings(hosts(t), dir, first.Add(90*time.Minute), &first, episodes) {
		filed[found.DeliveryID] = true
	}
	if len(filed) != 1 {
		t.Fatal(filed)
	}
}

func keys(found []workflow.Found) []string {
	var out []string
	for _, f := range found {
		out = append(out, f.DeliveryID)
	}
	return out
}

func TestADryRunReadsTheEpisodesFileAndNeverWritesIt(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(t.TempDir(), "episodes.json")
	before, err := os.ReadFile("../tests/fixtures/host_state/episodes.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, before, 0o644); err != nil {
		t.Fatal(err)
	}
	dry := &brine.HostReports{Dir: dir, Episodes: path}
	if got := keys(dry.Scan(hosts(t), now)); !slices.Equal(got, []string{"mac/stale/2026-11-10T13:30Z"}) {
		t.Fatal(got)
	}
	if after, _ := os.ReadFile(path); !bytes.Equal(after, before) {
		t.Fatalf("a dry run rewrote the file: %s", after)
	}
	fresh := filepath.Join(t.TempDir(), "episodes.json")
	if got := (&brine.HostReports{Dir: dir, Episodes: fresh}).Scan(hosts(t), now); len(got) != 1 {
		t.Fatal(keys(got))
	}
	if _, err := os.Stat(fresh); !os.IsNotExist(err) {
		t.Fatalf("a dry run wrote %s: %v", fresh, err)
	}
}

func TestTheEpisodesFileIsTheRustFormat(t *testing.T) {
	reports := &brine.HostReports{Dir: t.TempDir(), Episodes: "../tests/fixtures/host_state/episodes.json"}
	if got := keys(reports.Scan(hosts(t), now)); !slices.Equal(got, []string{"mac/stale/2026-11-10T13:30Z"}) {
		t.Fatalf("the fixture's outage started 13:30 and was last seen 14:45, so it continues: %v", got)
	}
}

func TestAGarbledEpisodesFileStillFilesAndIsReplaced(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(t.TempDir(), "episodes.json")
	if err := os.WriteFile(path, []byte("not json"), 0o644); err != nil {
		t.Fatal(err)
	}
	want := []string{"mac/stale/2026-11-10T15:00Z"}
	if got := keys((&brine.HostReports{Dir: dir, Episodes: path, Live: true}).Scan(hosts(t), now)); !slices.Equal(got, want) {
		t.Fatal(got)
	}
	restarted := &brine.HostReports{Dir: dir, Episodes: path, Live: true}
	if got := keys(restarted.Scan(hosts(t), now.Add(15*time.Minute))); !slices.Equal(got, want) {
		t.Fatal(got)
	}
}

func TestAnUnwritableEpisodesFileStillFilesAndKeepsTheKeyInMemory(t *testing.T) {
	blocker := filepath.Join(t.TempDir(), "not-a-dir")
	if err := os.WriteFile(blocker, nil, 0o644); err != nil {
		t.Fatal(err)
	}
	reports := &brine.HostReports{Dir: t.TempDir(), Episodes: filepath.Join(blocker, "episodes.json"), Live: true}
	want := []string{"mac/stale/2026-11-10T15:00Z"}
	for _, at := range []time.Time{now, now.Add(15 * time.Minute)} {
		if got := keys(reports.Scan(hosts(t), at)); !slices.Equal(got, want) {
			t.Fatal(at, got)
		}
	}
}

func TestASecondMissingOutageAfterARestartFilesAgain(t *testing.T) {
	got := replay(t, 480, func(m int) truth {
		if within(m, 60, 120) || within(m, 240, 300) {
			return truth{missing: true}
		}
		return status(0)
	}, 200)
	got.want(t, 2, 0)
}

func TestARestartMidFlapFilesOnce(t *testing.T) {
	got := replay(t, 540, func(m int) truth {
		if m >= 30 && m%40 < 30 {
			return status(2)
		}
		return status(0)
	}, 155)
	if got.filed() != 1 {
		t.Fatalf("%+v", got)
	}
}

func TestALiveBackfillBesideTheDaemonFilesAMissingOutageOnce(t *testing.T) {
	healthy := `{"host":"mac","generated_at":"2026-11-10T15:00:00Z","interval_seconds":300,"checks":[]}`
	dir := dirWith(t, map[string]string{"mac.json": healthy})
	path := filepath.Join(t.TempDir(), "episodes.json")
	daemon := &brine.HostReports{Dir: dir, Episodes: path, Live: true}
	if got := keys(daemon.Scan(hosts(t), now)); len(got) != 0 {
		t.Fatal(got)
	}
	if err := os.Remove(filepath.Join(dir, "mac.json")); err != nil {
		t.Fatal(err)
	}
	// `mise run prod -- backfill` in the same container, between two daemon scans.
	backfill := &brine.HostReports{Dir: dir, Episodes: path, Live: true}
	want := []string{"mac/stale/2026-11-10T15:05Z"}
	if got := keys(backfill.Scan(hosts(t), now.Add(5*time.Minute))); !slices.Equal(got, want) {
		t.Fatal("backfill", got)
	}
	if got := keys(daemon.Scan(hosts(t), now.Add(15*time.Minute))); !slices.Equal(got, want) {
		t.Fatal("daemon", got)
	}
	restarted := &brine.HostReports{Dir: dir, Episodes: path, Live: true}
	if got := keys(restarted.Scan(hosts(t), now.Add(30*time.Minute))); !slices.Equal(got, want) {
		t.Fatal("the daemon's write lost the backfill's outage", got)
	}
}

func TestAnEpisodesFileThatCannotBeReplacedStillFilesOncePerProcess(t *testing.T) {
	state := t.TempDir()
	path := filepath.Join(state, "episodes.json")
	if err := os.WriteFile(path, []byte(`{"outages":{},"current":{}}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(state, "episodes.next"), 0o755); err != nil {
		t.Fatal(err)
	}
	reports := &brine.HostReports{Dir: t.TempDir(), Episodes: path, Live: true}
	want := []string{"mac/stale/2026-11-10T15:00Z"}
	for _, minutes := range []int{0, 15, 30} {
		if got := keys(reports.Scan(hosts(t), now.Add(time.Duration(minutes)*time.Minute))); !slices.Equal(got, want) {
			t.Fatal("the file still holds no outage, but this process remembers one", minutes, got)
		}
	}
}

func outage(from, to int) func(int) truth {
	return func(m int) truth {
		if within(m, from, to) {
			return status(2)
		}
		return status(0)
	}
}

func silent(from, to int) func(int) truth {
	return func(m int) truth {
		if within(m, from, to) {
			return truth{silent: true}
		}
		return status(0)
	}
}

func TestACheckOkForOverTheHoldClosesItsTaskOnce(t *testing.T) {
	got := replay(t, 300, outage(60, 110))
	got.want(t, 1, 0)
	if len(got.recoveries) != 1 || got.recoveries[0] <= 110+60 {
		t.Fatalf("want one recovery over an hour after minute 110, got %v", got.recoveries)
	}
}

func TestACheckOkForUnderTheHoldStaysOpen(t *testing.T) {
	replay(t, 165, outage(60, 110)).want(t, 1, 1)
}

func TestAFlappingCheckClosesOnlyOnceItSettles(t *testing.T) {
	flapping := func(m int) truth {
		if within(m, 30, 300) && m%40 < 30 {
			return status(2)
		}
		return status(0)
	}
	replay(t, 300, flapping).want(t, 1, 1)
	replay(t, 480, flapping).want(t, 1, 0)
}

func TestARecoveryAfterARestartStillCloses(t *testing.T) {
	replay(t, 300, outage(60, 110), 150).want(t, 1, 0)
}

func TestABreakAfterACloseFilesANewTask(t *testing.T) {
	replay(t, 260, func(m int) truth {
		if within(m, 60, 110) || m >= 200 {
			return status(2)
		}
		return status(0)
	}).want(t, 2, 1)
}

func TestACollectorBackForOverTheHoldClosesItsStaleTaskOnce(t *testing.T) {
	got := replay(t, 480, silent(60, 120))
	got.want(t, 1, 0)
	after := slices.DeleteFunc(slices.Clone(got.resumes), func(m int) bool { return m <= 120 })
	if len(after) != 1 || after[0] <= 120+60 {
		t.Fatalf("want one resume over an hour after minute 120, got %v", got.resumes)
	}
	restarted := replay(t, 480, silent(60, 120), 150)
	restarted.want(t, 1, 0)
	if !slices.Equal(restarted.resumes, got.resumes) {
		t.Fatalf("a restart moved the resume: %v, want %v", restarted.resumes, got.resumes)
	}
}

func TestACollectorBackForUnderTheHoldStaysStale(t *testing.T) {
	replay(t, 170, silent(60, 120)).want(t, 1, 1)
}

func TestACollectorThatStuttersBackClosesNothingUntilItSettles(t *testing.T) {
	stutter := func(m int) truth {
		if within(m, 60, 120) || within(m, 150, 200) {
			return truth{silent: true}
		}
		return status(0)
	}
	replay(t, 270, stutter).want(t, 2, 2)
	replay(t, 480, stutter).want(t, 2, 0)
}

func TestAnUnreadableReportThatIsFixedCloses(t *testing.T) {
	replay(t, 480, func(m int) truth {
		if within(m, 60, 120) {
			return truth{invalid: true}
		}
		return status(0)
	}).want(t, 1, 0)
}

func TestALaggingCopyHoldsTheRecoveryUntilTheLastBrokenScanIsAnHourOld(t *testing.T) {
	dir := t.TempDir()
	episodes := &hoststate.Episodes{}
	at := func(clock string) time.Time {
		parsed, err := time.Parse(time.RFC3339, "2026-11-11T"+clock+":00Z")
		if err != nil {
			t.Fatal(err)
		}
		return parsed
	}
	for _, step := range []struct {
		scan, generated, since string
		status                 int
		want                   []string
	}{
		{"14:00", "13:35", "12:00", 2, []string{"mac/c/2026-11-11T12:00Z"}},
		// Ok for over an hour, but the 14:00 scan saw it broken, so a break now would continue
		// that outage.
		{"14:45", "14:40", "13:40", 0, nil},
		{"15:05", "15:00", "13:40", 0, []string{"mac/c/ok/2026-11-11T13:40Z"}},
	} {
		report := fmt.Sprintf(`{"host":"mac","generated_at":%q,"interval_seconds":300,"checks":[{"name":"c","status":%d,"since":%q,"output":""}]}`,
			at(step.generated).Format(time.RFC3339), step.status, at(step.since).Format(time.RFC3339))
		if err := os.WriteFile(filepath.Join(dir, "mac.json"), []byte(report), 0o644); err != nil {
			t.Fatal(err)
		}
		previous := at(step.scan).Add(-15 * time.Minute)
		found := brine.ScanFindings(hosts(t), dir, at(step.scan), &previous, episodes)
		found = slices.DeleteFunc(found, func(f workflow.Found) bool { return field(t, f, "kind") == "resumed" })
		if got := keys(found); !slices.Equal(got, step.want) {
			t.Fatalf("at %s: %v, want %v", step.scan, got, step.want)
		}
	}
}

func TestAnEndingThatIsNotOkOrNamesTheWrongThingIsMalformed(t *testing.T) {
	recovered := firstEvent(t)
	recovered["kind"] = "recovered"
	wantMalformed(t, recovered, "/status")

	resumed := firstEvent(t)
	resumed["kind"], resumed["status"] = "resumed", "ok"
	wantMalformed(t, resumed, "/check")

	stale := firstEvent(t)
	stale["kind"] = "stale"
	wantMalformed(t, stale, "/check")
}

func TestAFindingFromBeforeResolveHasNoOutageSoItIsMalformed(t *testing.T) {
	payload := firstEvent(t)
	delete(payload, "outage")
	wantMalformed(t, payload, "/outage")
}
