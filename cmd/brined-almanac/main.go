// Command brined-almanac is the Go port. It runs beside the Rust binary and, until cutover, acts
// on nothing: ALMANAC_READ_ONLY is 1 unless the environment gives it a value. See
// docs/adrs/0001-port-to-go-alongside-rust.md.
package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"

	"github.com/ivy/almanac/app"
	"github.com/ivy/almanac/effect"
	"github.com/ivy/almanac/model"
	"github.com/ivy/almanac/providers"

	"github.com/technicalpickles/brined-almanac/brine"
	"github.com/technicalpickles/brined-almanac/brine/bugsinkissues"
	"github.com/technicalpickles/brined-almanac/brine/hoststate"
	"github.com/technicalpickles/brined-almanac/brine/securityalerts"
	"github.com/technicalpickles/brined-almanac/compare"
	"github.com/technicalpickles/brined-almanac/cutover"
	"github.com/technicalpickles/brined-almanac/taskwarrior"
	"github.com/technicalpickles/brined-almanac/wiring"
)

// models are the workflows the binary runs, and the ones compare sends each recorded event to.
// A backfill scans in this order and stops at the first scan that errors. The other two scans
// error on the same network trouble that stops the puller, so host-state, which reads local files
// and reports that trouble, goes first. The order is Rust's (src/workflows/mod.rs).
var models = []model.Workflow{hoststate.Model, bugsinkissues.Model, securityalerts.Model}

func main() {
	// Almanac takes an empty value for not read-only, and a bare ALMANAC_READ_ONLY= in an env file
	// is a value someone forgot.
	if os.Getenv("ALMANAC_READ_ONLY") == "" {
		_ = os.Setenv("ALMANAC_READ_ONLY", "1")
	}
	app.Almanac{
		Name:       "brined-almanac",
		Vocabulary: brine.Vocabulary,
		Models:     models,
		Setup:      setup,
		Verbs: []app.Verb{
			{Name: "sync-check", Short: "Check the tasks side: read from skift, or pull the TaskChampion history into a throwaway replica.", Run: syncCheck},
			{Name: "cutover", Args: "[--apply]", Short: "Print the plan for resolving history in Bugsink, or carry it out with --apply.", Run: runCutover, Flags: cutoverFlags},
		},
		Commands: func() []*cobra.Command { return []*cobra.Command{compare.Command(models)} },
	}.Main()
}

// setup says on stderr what the run is connected to, as Rust does, and makes the providers.
func setup(_ context.Context, s app.Setting) (*providers.Set, error) {
	choice, err := wiring.Choose(os.LookupEnv)
	if err != nil {
		return nil, err
	}
	// Stderr, so the output of the verbs a program reads is untouched.
	fmt.Fprintf(os.Stderr, "brined-almanac: %s\n", wiring.StartupLine(choice, s.Switches.Mode == effect.Live))
	return wiring.Providers(os.LookupEnv, s.Switches)
}

// syncCheck checks the tasks side before the first filing needs it. For skift it reads from the
// graph, so a wrong address or identity fails here. For taskwarrior it pulls the real server's
// history into a throwaway replica, so a wrong URL, client id or encryption secret fails here.
func syncCheck(ctx context.Context, _ app.Setting, _ []string) (app.Said, error) {
	failed := func(err error) (app.Said, error) { return app.Said{}, fmt.Errorf("sync-check failed: %w", err) }
	dir, err := os.MkdirTemp("", "brined-almanac-sync-check-")
	if err != nil {
		return failed(err)
	}
	defer os.RemoveAll(dir)
	tasks, err := wiring.SyncCheckTasks(os.LookupEnv, dir)
	if err != nil {
		return failed(err)
	}
	switch tasks := tasks.(type) {
	case wiring.SkiftTasks:
		if err := wiring.SkiftCheck(ctx, tasks.Address); err != nil {
			return failed(err)
		}
		return app.Said{Human: "brined-almanac: skift ok, listed nodes", JSON: map[string]bool{"listed": true}}, nil
	case wiring.TaskwarriorTasks:
		pulled, err := taskwarrior.SyncCheck(ctx, tasks.Config)
		if err != nil {
			return failed(err)
		}
		return app.Said{
			Human: fmt.Sprintf("brined-almanac: sync ok, pulled %d task(s) from the server", pulled),
			JSON:  map[string]int{"pulled": pulled},
		}, nil
	}
	return failed(fmt.Errorf("no check for %v", tasks))
}

func cutoverFlags(flags *pflag.FlagSet) {
	flags.Bool("apply", false, "resolve and comment, instead of printing the plan")
}

// runCutover resolves history in Bugsink: cutover prints the plan, and cutover --apply carries
// it out unless ALMANAC_READ_ONLY is set.
func runCutover(ctx context.Context, s app.Setting, args []string) (app.Said, error) {
	if len(args) > 0 {
		return app.Said{}, fmt.Errorf("cutover takes only --apply, not %s", args[0])
	}
	apply, err := s.Flags.GetBool("apply")
	if err != nil {
		return app.Said{}, err
	}
	if apply && s.Switches.ReadOnly {
		return app.Said{}, errors.New("cutover --apply resolves Bugsink issues, and ALMANAC_READ_ONLY is set; set ALMANAC_READ_ONLY=0 to apply")
	}
	var out strings.Builder
	if err := cutover.Run(ctx, os.LookupEnv, apply, &out); err != nil {
		// What was printed before the failure, such as the issues already resolved, still shows.
		_, _ = os.Stdout.WriteString(out.String())
		return app.Said{}, fmt.Errorf("cutover failed: %w", err)
	}
	report := strings.TrimSuffix(out.String(), "\n")
	return app.Said{Human: report, JSON: map[string]any{"apply": apply, "report": report}}, nil
}
