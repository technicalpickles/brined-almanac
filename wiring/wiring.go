// Package wiring builds every provider brined-almanac's workflows and scans reach, once, from
// the environment. It is the Go port of src/providers.rs. An error names the missing or
// malformed variable and never carries a value, since the values include secrets.
package wiring

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"

	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/github"
	"github.com/ivy/almanac/providers"
	"github.com/ivy/almanac/runtime"
	"github.com/ivy/almanac/skift"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/bugsink"
	"github.com/technicalpickles/brined-almanac/cutover"
	"github.com/technicalpickles/brined-almanac/hoststate"
	"github.com/technicalpickles/brined-almanac/routing"
	"github.com/technicalpickles/brined-almanac/securityalerts"
	"github.com/technicalpickles/brined-almanac/taskwarrior"
	"github.com/technicalpickles/brined-almanac/tiers"
)

const (
	api                = "https://api.github.com"
	defaultReplicaDir  = "/var/lib/brined-almanac/taskchampion"
	defaultCursor      = "/var/lib/brined-almanac/bugsink/cursor"
	defaultTranscripts = "transcripts"
)

// Env reads one variable, as os.LookupEnv does.
type Env func(name string) (string, bool)

// set is the variable's value. `KEY=` in an env file sets the variable to nothing, which is not
// configuration, so an empty value is unset.
func (env Env) set(name string) (string, bool) {
	value, ok := env(name)
	return value, ok && value != ""
}

// Choice is which tracker the environment asks for: StoreRequired or a Route.
type Choice interface{ choice() }

func (StoreRequired) choice() {}
func (Route) choice()         {}

// Route sends task: targets to Tasks and everything else to GitHub.
type Route struct {
	// GithubToken empty prints the issues side instead of filing on GitHub.
	GithubToken string
	// Tasks is the one backlog task: targets go to. Nil prints, as LogTasks does.
	Tasks Tasks
}

// Tasks is where task: targets go: LogTasks, TaskwarriorTasks or SkiftTasks.
type Tasks interface{ tasks() }

// LogTasks prints what it would file.
type LogTasks struct{}

// TaskwarriorTasks files into a synced taskwarrior replica.
type TaskwarriorTasks struct{ Config taskwarrior.Config }

// SkiftTasks files nodes on the skift at Address, an http(s) URL or a unix socket path.
type SkiftTasks struct{ Address string }

func (LogTasks) tasks()         {}
func (TaskwarriorTasks) tasks() {}
func (SkiftTasks) tasks()       {}

// Format is the name alone.
func (LogTasks) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, "Log") }

// Format leaves out the sync URL, the client id and the encryption secret.
func (t TaskwarriorTasks) Format(f fmt.State, _ rune) {
	_, _ = fmt.Fprintf(f, "Taskwarrior(%q)", t.Config.DataDir)
}

// Format cuts the address to its scheme and host, since it may carry credentials.
func (t SkiftTasks) Format(f fmt.State, _ rune) {
	_, _ = fmt.Fprintf(f, "Skift(%s)", skiftHost(t.Address))
}

// Format names the sides and never the token, the encryption secret or a credential.
func (r Route) Format(f fmt.State, _ rune) {
	issues := "Log"
	if r.GithubToken != "" {
		issues = "Github"
	}
	tasks := r.Tasks
	if tasks == nil {
		tasks = LogTasks{}
	}
	_, _ = fmt.Fprintf(f, "Route{issues: %s, tasks: %v}", issues, tasks)
}

// StartupLine says what the daemon is connected to: the effective mode and both tracker sides,
// and nothing else from the environment. The wording is Rust's startup_line.
func StartupLine(choice Choice, live bool) string {
	mode := "dry-run"
	if live {
		mode = "live"
	}
	route, ok := choice.(Route)
	if !ok {
		return "mode=" + mode + " issues=unavailable tasks=unavailable (DATABASE_URL is not set, so no finding can be filed)"
	}
	issues, tasks := "log", "log"
	if route.GithubToken != "" {
		issues = "github"
	}
	switch t := route.Tasks.(type) {
	case SkiftTasks:
		tasks = "skift(" + skiftHost(t.Address) + ")"
	case TaskwarriorTasks:
		tasks = "taskwarrior"
	}
	return "mode=" + mode + " issues=" + issues + " tasks=" + tasks
}

// skiftHost is scheme://host[:port] of an address, without userinfo, path, query or fragment.
func skiftHost(address string) string {
	scheme, rest, ok := strings.Cut(address, "://")
	if !ok {
		return "unix socket"
	}
	if end := strings.IndexAny(rest, "/?#"); end >= 0 {
		rest = rest[:end]
	}
	return scheme + "://" + rest[strings.LastIndex(rest, "@")+1:]
}

// Choose reads the tracker settings.
func Choose(env Env) (Choice, error) {
	token, _ := env.set("GITHUB_TOKEN")
	tasks, err := chooseTasks(env)
	if err != nil {
		return nil, err
	}
	_, logged := tasks.(LogTasks)
	printsOnly := token == "" && logged
	if _, ok := env.set("DATABASE_URL"); !ok && !printsOnly {
		return StoreRequired{}, nil
	}
	return Route{GithubToken: token, Tasks: tasks}, nil
}

// chooseTasks picks the one backlog. With SKIFT_ADDRESS, the TASKCHAMPION_* variables other than
// the URL are ignored: compose.prod.yaml still passes the client id and the secret.
func chooseTasks(env Env) (Tasks, error) {
	address, hasSkift := env.set("SKIFT_ADDRESS")
	url, hasSync := env.set("TASKCHAMPION_SYNC_URL")
	switch {
	case hasSkift && hasSync:
		// Two backlogs at once would file each task twice or half the time, so pick one.
		return nil, errors.New("SKIFT_ADDRESS and TASKCHAMPION_SYNC_URL are both set")
	case hasSkift:
		// Upstream's client reads anything without a scheme as a socket path, so a bare
		// hostname would start cleanly and fail every filing.
		web := strings.HasPrefix(address, "http://") || strings.HasPrefix(address, "https://")
		if !web && !strings.HasPrefix(address, "/") {
			return nil, errors.New("SKIFT_ADDRESS is not an http(s) URL or an absolute socket path")
		}
		return SkiftTasks{Address: address}, nil
	case hasSync:
		return taskwarriorTasks(env, url)
	}
	// Without this, a lost URL line would fall back to printing, and a live run would mark
	// every task finding applied without filing it.
	for _, key := range []string{"TASKCHAMPION_CLIENT_ID", "TASKCHAMPION_ENCRYPTION_SECRET"} {
		if _, ok := env.set(key); ok {
			return nil, fmt.Errorf("%s is set but TASKCHAMPION_SYNC_URL is not", key)
		}
	}
	return LogTasks{}, nil
}

func taskwarriorTasks(env Env, url string) (Tasks, error) {
	required := func(key string) (string, error) {
		if value, ok := env.set(key); ok {
			return value, nil
		}
		return "", fmt.Errorf("TASKCHAMPION_SYNC_URL is set but %s is not", key)
	}
	raw, err := required("TASKCHAMPION_CLIENT_ID")
	if err != nil {
		return nil, err
	}
	clientID, ok := parseUUID(raw)
	if !ok {
		return nil, errors.New("TASKCHAMPION_CLIENT_ID is not a UUID")
	}
	secret, err := required("TASKCHAMPION_ENCRYPTION_SECRET")
	if err != nil {
		return nil, err
	}
	dir, ok := env.set("TASKCHAMPION_REPLICA_DIR")
	if !ok {
		dir = defaultReplicaDir
	}
	return TaskwarriorTasks{Config: taskwarrior.Config{
		DataDir: dir,
		Server:  taskwarrior.Server{Remote: &taskwarrior.Remote{URL: url, ClientID: clientID, EncryptionSecret: secret}},
	}}, nil
}

// parseUUID accepts the forms Rust's uuid crate parses (simple, hyphenated, braced and urn) and
// returns the hyphenated lowercase form.
func parseUUID(s string) (string, bool) {
	s = strings.ToLower(s)
	switch {
	case len(s) == 45 && strings.HasPrefix(s, "urn:uuid:"):
		s = s[9:]
	case len(s) == 38 && s[0] == '{' && s[37] == '}':
		s = s[1:37]
	}
	if len(s) == 36 {
		if s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' {
			return "", false
		}
		s = strings.ReplaceAll(s, "-", "")
	}
	if len(s) != 32 || strings.Trim(s, "0123456789abcdef") != "" {
		return "", false
	}
	return s[:8] + "-" + s[8:12] + "-" + s[12:16] + "-" + s[16:20] + "-" + s[20:], true
}

// SyncCheckTasks is the tasks side `sync-check` checks, never LogTasks. A taskwarrior side is
// pointed at dataDir instead of the daemon's own replica, so the check starts empty.
func SyncCheckTasks(env Env, dataDir string) (Tasks, error) {
	choice, err := Choose(env)
	if err != nil {
		return nil, err
	}
	route, ok := choice.(Route)
	if !ok {
		return nil, errors.New("DATABASE_URL is not set")
	}
	switch tasks := route.Tasks.(type) {
	case SkiftTasks:
		return tasks, nil
	case TaskwarriorTasks:
		tasks.Config.DataDir = dataDir
		return tasks, nil
	}
	return nil, errors.New("neither SKIFT_ADDRESS nor TASKCHAMPION_SYNC_URL is set")
}

// SkiftCheck reads from skift, which proves the address answers and the caller's identity may
// read the graph. A wrong address or an unbound tailnet node fails here, not at the first filing.
// Upstream's client reads every page of a listing, so it asks for a label no node carries.
func SkiftCheck(ctx context.Context, address string) error {
	filter := skift.NodeFilter{Labels: []string{"almanac-sync-check"}}
	_, err := skift.NewClient(address).Nodes(ctx, filter, skift.Refs)
	return err
}

// TrackerFrom builds the tracker a Choice names. Nothing here opens a connection.
func TrackerFrom(choice Choice) effect.Tracker {
	route, ok := choice.(Route)
	if !ok {
		return StoreRequired{}
	}
	var issues effect.Tracker = LogTracker{}
	if route.GithubToken != "" {
		client := github.New(api, github.Token(route.GithubToken))
		issues = NewPrivateOnly(github.NewIssues(client, ""), githubVisibility{client})
	}
	var tasks effect.Tracker = LogTracker{}
	switch t := route.Tasks.(type) {
	case SkiftTasks:
		tasks = routing.ProjectTargets{Tracker: skift.NewTracker(t.Address)}
	case TaskwarriorTasks:
		tasks = taskwarrior.New(t.Config)
	}
	return routing.Router{Issues: issues, Tasks: tasks}
}

// TiersFrom loads the committed tiers plus the private file LOCAL_TIERS names.
func TiersFrom(env Env) (*tiers.Tiers, error) {
	local, _ := env.set("LOCAL_TIERS")
	loaded, err := tiers.Load(local)
	if err != nil {
		return nil, fmt.Errorf("LOCAL_TIERS: %w", err)
	}
	return loaded, nil
}

// AlertsClientFrom is the read-only client for GITHUB_ALERTS_TOKEN, or none without one.
func AlertsClientFrom(env Env) brine.AlertsClient {
	token, ok := env.set("GITHUB_ALERTS_TOKEN")
	if !ok {
		return brine.AlertsClient{}
	}
	return brine.AlertsClient{Client: securityalerts.NewClient(api, github.Token(token), github.ReadOnly())}
}

// OpenNodesFrom is the scan's view of skift when tasks go there, and none otherwise.
func OpenNodesFrom(choice Choice) brine.OpenNodes {
	if route, ok := choice.(Route); ok {
		if tasks, ok := route.Tasks.(SkiftTasks); ok {
			return brine.OpenNodes{Client: skift.NewClient(tasks.Address)}
		}
	}
	return brine.OpenNodes{}
}

// BugsinkClientFrom is the shipper for BUGSINK_DSN, or none when it is unset. The error never
// carries the DSN, which holds a key.
func BugsinkClientFrom(env Env, live bool) (brine.BugsinkClient, error) {
	raw, ok := env.set("BUGSINK_DSN")
	if !ok {
		return brine.BugsinkClient{Live: live}, nil
	}
	dsn, err := bugsink.ParseDsn(raw)
	if err != nil {
		return brine.BugsinkClient{}, err
	}
	cursor, ok := env.set("BUGSINK_CURSOR")
	if !ok {
		cursor = defaultCursor
	}
	return brine.BugsinkClient{Sender: bugsink.New(dsn, bugsink.Cursor{Path: cursor}, live), Live: live}, nil
}

// BugsinkReaderFrom is the reader for BUGSINK_API_TOKEN and BUGSINK_DSN, or none when either is
// unset. GITHUB_TOKEN adds the GitHub side, which closed almanac issues are read from.
func BugsinkReaderFrom(env Env, live bool) (brine.BugsinkReader, error) {
	raw, hasDsn := env.set("BUGSINK_DSN")
	token, hasToken := env.set("BUGSINK_API_TOKEN")
	if !hasDsn || !hasToken {
		return brine.BugsinkReader{}, nil
	}
	dsn, err := bugsink.ParseDsn(raw)
	if err != nil {
		return brine.BugsinkReader{}, err
	}
	reading := &brine.Reading{Bugsink: cutover.NewBugsink(dsn, token), Live: live}
	if gh, ok := env.set("GITHUB_TOKEN"); ok {
		reading.Github = cutover.NewGithub(gh)
	}
	return brine.BugsinkReader{Reading: reading}, nil
}

// checkBugsinkDestination refuses BUGSINK_ISSUES_DESTINATION=skift, which Rust supports and this
// port does not yet: bugsink-issues would file on GitHub instead, and say nothing. An empty value is
// unset.
func checkBugsinkDestination(env Env) error {
	switch destination, _ := env.set("BUGSINK_ISSUES_DESTINATION"); destination {
	case "", "github":
		return nil
	case "skift":
		return errors.New("BUGSINK_ISSUES_DESTINATION is skift, which the Go port does not support yet: unset it or set it to github, or run the Rust binary")
	default:
		return errors.New("BUGSINK_ISSUES_DESTINATION is not github or skift")
	}
}

// Providers is every provider, from env. A live run is almanac's own rule, ALMANAC_MODE=live
// and no --dry-run (and, in Go, no ALMANAC_READ_ONLY), which the shipper and the Bugsink reader
// need because they write outside almanac's effects.
func Providers(env Env, switches runtime.Switches) (*providers.Set, error) {
	transcripts, ok := env("BRENT_TRANSCRIPTS")
	if !ok {
		transcripts = defaultTranscripts
	}
	choice, err := Choose(env)
	if err != nil {
		return nil, err
	}
	loaded, err := TiersFrom(env)
	if err != nil {
		return nil, err
	}
	hosts, err := hoststate.LoadHosts()
	if err != nil {
		return nil, err
	}
	live := switches.Mode == effect.Live
	client, err := BugsinkClientFrom(env, live)
	if err != nil {
		return nil, err
	}
	if err := checkBugsinkDestination(env); err != nil {
		return nil, err
	}
	reader, err := BugsinkReaderFrom(env, live)
	if err != nil {
		return nil, err
	}
	set := providers.New()
	providers.Provide(set, loaded)
	providers.Provide(set, hosts)
	providers.Provide(set, brine.HostReportsFrom(func(name string) string { value, _ := env(name); return value }, live))
	providers.Provide(set, AlertsClientFrom(env))
	providers.Provide(set, OpenNodesFrom(choice))
	providers.Provide(set, client)
	providers.Provide(set, reader)
	providers.Provide(set, brine.Transcripts{Dir: transcripts})
	providers.Provide(set, TrackerFrom(choice))
	return set, nil
}
