// Command site builds the website, and with --serve previews it locally.
package main

import (
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"time"

	"github.com/technicalpickles/brined-almanac/site"
)

func main() {
	root := flag.String("root", ".", "repository root, which doc links are checked against")
	out := flag.String("out", "dist/site", "directory to build into")
	serve := flag.String("serve", "", "after building, serve the site on this address (port 0 picks one)")
	flag.Parse()

	if err := run(*root, *out, *serve); err != nil {
		fmt.Fprintln(os.Stderr, "site:", err)
		os.Exit(1)
	}
}

func run(root, out, serve string) error {
	if err := site.Build(root, out, time.Now().UTC()); err != nil {
		return err
	}
	if serve == "" {
		return nil
	}
	l, err := net.Listen("tcp", serve)
	if err != nil {
		return err
	}
	fmt.Printf("http://%s/brinestead/\n", l.Addr())
	return http.Serve(l, handler(out))
}

// handler serves dir under /brinestead/, the path GitHub Pages gives the site.
func handler(dir string) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("/brinestead/", http.StripPrefix("/brinestead", http.FileServer(http.Dir(dir))))
	mux.Handle("/{$}", http.RedirectHandler("/brinestead/", http.StatusFound))
	return mux
}
