package compare

import (
	"cmp"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
)

// Filed is one filing as a side's LogTracker printed it: the tracker key, with the id of the run
// that filed it written {run}, and the body.
type Filed struct {
	Key  string `json:"key"`
	Body Body   `json:"body"`
}

// Body is a filed body's lines. It carries the event's text, so it is only ever shown as a line
// count and a hash.
type Body []string

// Hash is the start of the body's sha256, enough to tell two bodies apart in a report.
func (b Body) Hash() string {
	sum := sha256.Sum256([]byte(strings.Join(b, "\n")))
	return hex.EncodeToString(sum[:4])
}

func (b Body) MarshalJSON() ([]byte, error) {
	return json.Marshal(struct {
		Lines  int    `json:"lines"`
		Sha256 string `json:"sha256"`
	}{len(b), b.Hash()})
}

// filingLine starts each filing a LogTracker prints. The title follows it on the same line, and
// the body on the lines after, up to the next filing.
const filingLine = "FILE key="

// Resolved is one resolve as a side's LogTracker printed it: the tracker key, written as
// [Filed.Key] is, and what it closes. The evidence is left out, since the effects already compare
// it as the resolve's title.
type Resolved struct {
	Key string `json:"key"`
	// Closes is "filed" and the tracker keys of the filings it closes, or "named" and the
	// tracker's own name for the item.
	Closes string `json:"closes"`
}

// resolveLine starts each resolve a LogTracker prints, with the evidence on the next line.
const resolveLine = "RESOLVE key="

// filing is one filing or resolve as printed, its key not yet tied to a run.
type filing struct {
	key  string
	body Body
	// closes is set for a resolve, which has no body.
	closes string
}

// closesOf reads what a printed resolve closes from the rest of its line. Rust prints
// item=Filed(["run-1:0"]) or item=Named(Slug("12")), and Go prints name=12 keys=[] or
// name= keys=[run-1:0].
func closesOf(rest string) (string, error) {
	if _, item, ok := strings.Cut(rest, " item="); ok {
		d, _, err := parseDebug(item)
		if err != nil {
			return "", err
		}
		if d.name == "Named" {
			return "named " + d.str(), nil
		}
		if d.name != "Filed" || len(d.items) != 1 {
			return "", fmt.Errorf("resolved an item that is neither Named nor Filed")
		}
		var keys []string
		for _, key := range d.items[0].items {
			keys = append(keys, key.str())
		}
		return "filed [" + strings.Join(keys, " ") + "]", nil
	}
	_, item, ok := strings.Cut(rest, " name=")
	name, keys, more := strings.Cut(item, " keys=")
	if !ok || !more {
		return "", fmt.Errorf("resolved without naming an item")
	}
	if name != "" {
		return "named " + name, nil
	}
	return "filed " + keys, nil
}

func resolvedOf(resolved []Resolved) string {
	if len(resolved) == 0 {
		return "(none)"
	}
	parts := make([]string, len(resolved))
	for i, r := range resolved {
		parts[i] = r.Key + " closes " + r.Closes
	}
	return "[" + strings.Join(parts, "; ") + "]"
}

// parseFilings reads what a LogTracker printed. Both sides print a filing as
// "FILE key=K target=T title=Q", a newline, the body and a newline. The title is left out, since
// the effects already compare it and the two sides quote it differently (Rust {:?}, Go %q). A
// body line that starts "FILE key=" reads as a filing of its own, the same way on both sides.
func parseFilings(text string) ([]filing, error) {
	if text == "" {
		return nil, nil
	}
	var out []filing
	resolving := false
	for _, line := range strings.Split(strings.TrimSuffix(text, "\n"), "\n") {
		if rest, ok := strings.CutPrefix(line, filingLine); ok {
			key, _, _ := strings.Cut(rest, " ")
			out = append(out, filing{key: key, body: Body{}})
			resolving = false
			continue
		}
		if rest, ok := strings.CutPrefix(line, resolveLine); ok {
			key, item, _ := strings.Cut(rest, " ")
			closes, err := closesOf(" " + item)
			if err != nil {
				return nil, err
			}
			out = append(out, filing{key: key, closes: closes})
			resolving = true
			continue
		}
		if resolving {
			continue
		}
		if len(out) == 0 {
			return nil, fmt.Errorf("printed %d byte(s) before the first filing", len(text))
		}
		last := &out[len(out)-1]
		last.body = append(last.body, line)
	}
	return out, nil
}

// inRunOrder puts runs, and runIDs with them, in the order the events were queued, since neither
// side promises the order they settle in. An outcome with no run goes last.
func inRunOrder(runs []Run, runIDs []string) {
	number := func(id string) int {
		n, err := strconv.Atoi(strings.TrimPrefix(id, "run-"))
		if err != nil {
			return math.MaxInt
		}
		return n
	}
	type settled struct {
		run Run
		id  string
	}
	all := make([]settled, len(runs))
	for i := range runs {
		all[i] = settled{runs[i], runIDs[i]}
	}
	slices.SortStableFunc(all, func(a, b settled) int { return cmp.Compare(number(a.id), number(b.id)) })
	for i, s := range all {
		runs[i], runIDs[i] = s.run, s.id
	}
}

// fileUnder gives each filing to the run whose id starts its key, with the runs in the order they
// were queued. runIDs are the runs' ids, in the order of runs, and empty for an outcome with no run.
func fileUnder(runs []Run, runIDs []string, filings []filing) error {
	inRunOrder(runs, runIDs)
	for _, f := range filings {
		at := -1
		for i, id := range runIDs {
			if id != "" && strings.HasPrefix(f.key, id+":") {
				at = i
			}
		}
		if at < 0 {
			return fmt.Errorf("filed under key %s, which is no run's", strconv.Quote(f.key))
		}
		key := "{run}" + strings.TrimPrefix(f.key, runIDs[at])
		if f.closes != "" {
			runs[at].Resolved = append(runs[at].Resolved, Resolved{Key: key, Closes: f.closes})
			continue
		}
		runs[at].Filed = append(runs[at].Filed, Filed{Key: key, Body: f.body})
	}
	return nil
}

// bodyDifference names the lines two bodies differ on, by position, and each body's hash.
func bodyDifference(rust, golang Body) string {
	var lines []string
	for i := range max(len(rust), len(golang)) {
		if i >= len(rust) || i >= len(golang) || rust[i] != golang[i] {
			lines = append(lines, strconv.Itoa(i+1))
		}
	}
	const shown = 10
	more := ""
	if len(lines) > shown {
		more = fmt.Sprintf(" and %d more", len(lines)-shown)
		lines = lines[:shown]
	}
	return fmt.Sprintf("line(s) %s%s differ (rust %d line(s) %s, go %d line(s) %s)",
		strings.Join(lines, ", "), more, len(rust), rust.Hash(), len(golang), golang.Hash())
}
