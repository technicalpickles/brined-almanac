package site

import (
	"bytes"
	"embed"
	"fmt"
	"html/template"
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"
)

//go:embed loop.toml templates static
var files embed.FS

// numberedLap is a lap and the number its first step carries, so numbering runs across laps.
type numberedLap struct {
	Lap
	Start int
}

type loopPage struct {
	Base   string // path from the page back to the site's root, empty for index.html
	Laps   []numberedLap
	Pieces []Piece
}

// Build writes the site to out. root is the repository, which doc links are checked against.
func Build(root, out string, today time.Time) error {
	text, err := files.ReadFile("loop.toml")
	if err != nil {
		return err
	}
	loop, err := Parse(string(text), today)
	if err != nil {
		return fmt.Errorf("loop.toml: %w", err)
	}

	tmpl, err := template.New("layout.html").Funcs(template.FuncMap{
		"day":   day,
		"short": func(t time.Time) string { return t.Format("Jan 2") },
		"doc":   func(path string) (string, error) { return docURL(root, path) },
	}).ParseFS(files, "templates/layout.html", "templates/loop.html")
	if err != nil {
		return err
	}
	data := loopPage{Pieces: loop.Pieces}
	start := 1
	for _, lap := range loop.Laps {
		data.Laps = append(data.Laps, numberedLap{lap, start})
		start += len(lap.Steps)
	}
	// Render before writing, so a bad template or link leaves out as it was.
	var index bytes.Buffer
	if err := tmpl.Execute(&index, data); err != nil {
		return err
	}

	if err := os.MkdirAll(out, 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(out, "index.html"), index.Bytes(), 0o644); err != nil {
		return err
	}
	static, err := fs.Sub(files, "static")
	if err != nil {
		return err
	}
	return fs.WalkDir(static, ".", func(name string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		b, err := fs.ReadFile(static, name)
		if err != nil {
			return err
		}
		return os.WriteFile(filepath.Join(out, name), b, 0o644)
	})
}

// docURL turns a repository path into its address on GitHub. It fails when root has no such file.
// The path may name a directory and may end in #anchor.
func docURL(root, path string) (string, error) {
	file, anchor, _ := strings.Cut(path, "#")
	if !filepath.IsLocal(file) {
		return "", fmt.Errorf("doc link %q is not a path inside the repository", path)
	}
	info, err := os.Stat(filepath.Join(root, file))
	if err != nil {
		return "", fmt.Errorf("doc link %q: %w", path, err)
	}
	kind := "blob"
	if info.IsDir() {
		kind = "tree"
	}
	u := url.URL{
		Scheme:   "https",
		Host:     "github.com",
		Path:     "/technicalpickles/brinestead/" + kind + "/main/" + file,
		Fragment: anchor,
	}
	return u.String(), nil
}
