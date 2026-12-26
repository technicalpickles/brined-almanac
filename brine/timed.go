package brine

import (
	"context"
	"log/slog"
	"time"

	"github.com/ivy/almanac/workflow"
)

type scanFunc = func(context.Context, *workflow.Scanner) ([]workflow.Found, error)

// timed logs how long each of a workflow's scans took, failed ones included. almanac logs
// nothing per scan, which leaves no way to say which scan a slow tick's time went to. It logs
// to slog.Default, which the daemon sets to its own logger. It is the Go port of
// src/workflows/timed.rs.
func timed(name string, scan scanFunc) scanFunc {
	return func(ctx context.Context, scanner *workflow.Scanner) ([]workflow.Found, error) {
		started := time.Now()
		found, err := scan(ctx, scanner)
		slog.InfoContext(ctx, "workflow scan finished",
			"workflow", name, "seconds", time.Since(started).Seconds(), "ok", err == nil)
		return found, err
	}
}
