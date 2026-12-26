package main

import (
	"bytes"
	"net"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/technicalpickles/brined-almanac/internal/fakeskift"
)

func build(t *testing.T) string {
	t.Helper()
	binary := filepath.Join(t.TempDir(), "brined-almanac")
	if out, err := exec.Command("go", "build", "-o", binary, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, out)
	}
	return binary
}

// run runs the binary with env and nothing else from this process.
func run(binary, dir string, env []string, args ...string) (stdout, stderr string, err error) {
	cmd := exec.Command(binary, args...)
	cmd.Dir = dir
	cmd.Env = append([]string{"HOME=" + dir}, env...)
	var out, errs bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errs
	err = cmd.Run()
	return out.String(), errs.String(), err
}

func TestTheBinaryOnASkiftAddress(t *testing.T) {
	binary, dir := build(t), t.TempDir()
	skift := fakeskift.New(t)
	env := []string{
		// Nothing listens here: neither verb below may need the database.
		"DATABASE_URL=postgres://almanac@127.0.0.1:1/almanac",
		"SKIFT_ADDRESS=" + skift.URL,
		"TASKCHAMPION_CLIENT_ID=6f1d2c3b-4a5e-4f60-8172-839a4b5c6d7e",
		"TASKCHAMPION_ENCRYPTION_SECRET=s3cret-as-stored",
		"ALMANAC_MODE=live",
	}

	stdout, stderr, err := run(binary, dir, env, "sync-check")
	if err != nil || stdout != "brined-almanac: skift ok, listed nodes\n" {
		t.Fatalf("sync-check: %v, %q, %q", err, stdout, stderr)
	}
	if got := skift.Methods(); !slices.Equal(got, []string{"ListNodes"}) {
		t.Fatal(got)
	}

	// The binary is read-only unless told otherwise, so ALMANAC_MODE=live is not live.
	line := "brined-almanac: mode=dry-run issues=log tasks=skift(" + skift.URL + ")\n"
	// check fails here, at the database, after it has said what it is connected to.
	// An empty value, as ALMANAC_READ_ONLY= in a prod.env gives, tells it nothing.
	for _, env := range [][]string{env, append(slices.Clone(env), "ALMANAC_READ_ONLY=")} {
		_, stderr, _ = run(binary, dir, env, "check")
		if !strings.HasPrefix(stderr, line) {
			t.Errorf("check with %q said %q, want %q first", env[len(env)-1], stderr, line)
		}
	}
	_, stderr, _ = run(binary, dir, append(env, "ALMANAC_READ_ONLY=0"), "check")
	if want := strings.Replace(line, "dry-run", "live", 1); !strings.HasPrefix(stderr, want) {
		t.Errorf("check said %q, want %q first", stderr, want)
	}
}

func TestTheBinarySyncCheckFailsWhenSkiftDoesNotAnswer(t *testing.T) {
	binary, dir := build(t), t.TempDir()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	address := "http://" + listener.Addr().String()
	_ = listener.Close()

	env := []string{"DATABASE_URL=postgres://almanac@127.0.0.1:1/almanac", "SKIFT_ADDRESS=" + address}
	stdout, stderr, err := run(binary, dir, env, "sync-check")
	// "could not be reached" shows the failure is skift's, not an earlier one in the environment.
	if err == nil || !strings.Contains(stderr, "sync-check failed") || !strings.Contains(stderr, "could not be reached") ||
		strings.Contains(stdout+stderr, "skift ok") {
		t.Fatalf("sync-check: %v, %q, %q", err, stdout, stderr)
	}
}
