package site

import (
	"html/template"
	"io/fs"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"
)

// built builds the real site and returns its directory.
func built(t *testing.T) string {
	t.Helper()
	out := t.TempDir()
	if err := Build("..", out, time.Now().UTC()); err != nil {
		t.Fatal(err)
	}
	return out
}

func read(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// pages returns the built files with one of the extensions, keyed by path under dir.
func pages(t *testing.T, dir string, exts ...string) map[string]string {
	t.Helper()
	found := map[string]string{}
	err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !slices.Contains(exts, filepath.Ext(p)) {
			return err
		}
		rel, err := filepath.Rel(dir, p)
		found[filepath.ToSlash(rel)] = read(t, p)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(found) == 0 {
		t.Fatalf("no %v files in %s", exts, dir)
	}
	return found
}

func TestDocURL(t *testing.T) {
	const repo = "https://github.com/technicalpickles/brinestead/"
	for in, want := range map[string]string{
		"docs/workflows.md#farmhand": repo + "blob/main/docs/workflows.md#farmhand",
		"docs/adrs":                  repo + "tree/main/docs/adrs",
	} {
		got, err := docURL("..", in)
		if err != nil || got != want {
			t.Errorf("docURL(%q) = %q, %v, want %q", in, got, err, want)
		}
	}
	for _, in := range []string{"docs/nope.md", "../x", "/etc/hosts"} {
		if _, err := docURL("..", in); err == nil || !strings.Contains(err.Error(), in) {
			t.Errorf("docURL(%q) error = %v, want one naming the path", in, err)
		}
	}
}

func TestBuildShowsEverything(t *testing.T) {
	index := read(t, filepath.Join(built(t), "index.html"))
	loop, err := Parse(read(t, "loop.toml"), time.Now().UTC())
	if err != nil {
		t.Fatal(err)
	}
	var want []string
	for _, lap := range loop.Laps {
		want = append(want, lap.Title)
		for _, s := range lap.Steps {
			want = append(want, s.What, s.Left)
		}
	}
	for _, p := range loop.Pieces {
		want = append(want, p.Name, string(p.State), p.Basis, day(p.Checked))
	}
	for _, w := range want {
		if !strings.Contains(index, template.HTMLEscapeString(w)) {
			t.Errorf("index.html does not show %q", w)
		}
	}
	if !strings.Contains(index, `<ol start="4"`) {
		t.Error("the second lap does not carry on the first lap's numbers")
	}
}

func TestStepsShowWithoutScript(t *testing.T) {
	index := read(t, filepath.Join(built(t), "index.html"))
	steps := regexp.MustCompile(`<li\b[^>]*\bclass="step"[^>]*>`).FindAllString(index, -1)
	if len(steps) != 6 {
		t.Fatalf("got %d steps, want 6", len(steps))
	}
	for _, li := range steps {
		if regexp.MustCompile(`\s(hidden|style)\b`).MatchString(li) {
			t.Errorf("a step is hidden without the script: %s", li)
		}
	}
	controls := regexp.MustCompile(`<div\b[^>]*\bclass="controls"[^>]*>`).FindString(index)
	if !regexp.MustCompile(`\shidden\b`).MatchString(controls) {
		t.Errorf("the step buttons show without the script: %q", controls)
	}
}

func TestLoadsNothingFromElsewhere(t *testing.T) {
	remote := []*regexp.Regexp{
		regexp.MustCompile(`(?i)<(script|link|img|iframe)\b[^>]*\b(src|href)\s*=\s*["']?\s*(https?:|//)`),
		regexp.MustCompile(`(?i)(@import\s+(url\()?|url\()\s*["']?\s*(https?:|//)`),
	}
	for name, text := range pages(t, built(t), ".html", ".css") {
		for _, re := range remote {
			if hit := re.FindString(text); hit != "" {
				t.Errorf("%s loads from another origin: %s", name, hit)
			}
		}
	}
}

func TestLocalLinksResolve(t *testing.T) {
	out := built(t)
	attr := regexp.MustCompile(`\s(?:href|src)="([^"]*)"`)
	local := 0
	for name, text := range pages(t, out, ".html") {
		for _, m := range attr.FindAllStringSubmatch(text, -1) {
			u, err := url.Parse(m[1])
			if err != nil {
				t.Fatalf("%s: %v", name, err)
			}
			if u.Scheme != "" {
				continue
			}
			local++
			if m[1] == "" || strings.HasPrefix(m[1], "/") {
				t.Errorf("%s: %q is not a relative link", name, m[1])
				continue
			}
			target := path.Join(path.Dir(name), u.Path)
			if strings.HasSuffix(u.Path, "/") {
				target = path.Join(target, "index.html")
			}
			if info, err := os.Stat(filepath.Join(out, filepath.FromSlash(target))); err != nil || info.IsDir() {
				t.Errorf("%s: %q names no file in the output", name, m[1])
			}
		}
	}
	if local == 0 {
		t.Error("found no local links, so nothing was checked")
	}
}

func TestNoPrivateRepo(t *testing.T) {
	for name, text := range pages(t, built(t), ".html") {
		if strings.Contains(text, "github.com/technicalpickles/pickleclaw") {
			t.Errorf("%s links to a private repository", name)
		}
	}
}
