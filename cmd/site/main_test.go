package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestHandlerServesUnderBrinestead(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"index.html", "style.css"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(name), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	h := handler(dir)
	for _, c := range []struct {
		path     string
		status   int
		location string
	}{
		{"/brinestead/", http.StatusOK, ""},
		{"/brinestead/style.css", http.StatusOK, ""},
		{"/style.css", http.StatusNotFound, ""},
		{"/", http.StatusFound, "/brinestead/"},
	} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest(http.MethodGet, c.path, nil))
		if w.Code != c.status || w.Header().Get("Location") != c.location {
			t.Errorf("GET %s = %d %q, want %d %q", c.path, w.Code, w.Header().Get("Location"), c.status, c.location)
		}
	}
}
