# Porting plan: Rust to Go

**Resumed 2026-12-24**, after a pause from 2026-12-16. [ADR 0001](adrs/0001-port-to-go-alongside-rust.md) says why. Rust behaviour is frozen until cutover, except for bug fixes.

The port follows Rust `main` and nothing else. Behaviour that is not on `main` yet, such as the tracker `Resolve` effect ([steading-ai/almanac#33](https://github.com/steading-ai/almanac/pull/33), merged upstream) as brined's PR [#38](https://github.com/technicalpickles/brined-almanac/pull/38) uses it, comes over only after it lands in Rust. `Resolve` is now in Rust and in upstream's Go library.

The order below comes from `use crate::` edges in `src/`, leaves first. Each step ends in a check against the Rust: the same table cases as the Rust test file, run on the Go side, with the Rust test run beside it. Status lives in the table, not in prose.

Sizes are Rust lines in `src/` and `tests/` at `ea999b3`.

| # | Unit | Rust src / tests | Depends on | Blocker | Status |
|---|---|---|---|---|---|
| 0 | `classes` | 86 / 203 | none | none | done |
| 1 | `routing` | 191 / 98 | none | none | done |
| 2 | `bugsink_api` | 134 / 250 | none | none | done |
| 3 | `transcript` | 355 / 364 | none | none | done |
| 4 | `tiers` | 111 / 157 | routing | none | done |
| 5 | `host_state` (rules) | 477 / 407 | routing | none | done |
| 6 | `bugsink` | 260 / 332 | classes, transcript | `reveal` boundary (see go-touch-points.md) | done |
| 7 | `cutover` | 630 / 314 | bugsink, bugsink_api | none | done |
| 8 | `taskwarrior` | 469 / 243 | providers, routing | No Go TaskChampion. Decided: shell out to `task` | done. Creates through `task import` so titles are never parsed as `task` syntax. The Go image (`go.Containerfile`) leaves `task` out, because production files tasks in skift. If the taskwarrior route is wanted in it, install taskwarrior 3 |
| 9 | `resolve_on_close` | 70 / 192 | cutover | none. It resolves or mutes the Bugsink issue through the Bugsink API, not an almanac effect | done |
| 10 | workflow `host_state` | 308 / 440 | host_state, routing | Go engine as a module | done, as a checked model in `brine/hoststate`. Its parse refuses what Rust's parse refuses, through brined's own decoder types ([#59](https://github.com/technicalpickles/brined-almanac/pull/59), see go-touch-points.md) |
| 11 | workflow `security_alerts` | 704 / 565 | routing, tiers | Go engine, GitHub alerts client | done, as a checked model in `brine/securityalerts`, with its rules and GitHub reads in `securityalerts` and its event, observer and scan in `brine`. Checked against the Rust tests through almanac's runtime and a recording tracker. A project that is a slug but not a taskwarrior project is malformed at parse, as in Rust ([#59](https://github.com/technicalpickles/brined-almanac/pull/59)). The Dependabot switch call retries and waits out a rate limit as almanac's own reads do, through `securityalerts.Client.Retry`, which defaults to `github.DefaultRetry()` (`securityalerts/read.go:36-108`, [#53](https://github.com/technicalpickles/brined-almanac/pull/53)). Not matched: the model has 66 rules because a title cannot list a variable set of counts (see go-touch-points.md) |
| 12 | workflow `bugsink_issues` | 349 / 802 | bugsink, cutover, classes, resolve_on_close | Go engine as a module | done, as a checked model in `brine/bugsinkissues`, with its scan and `settle_closed` in `brine`. Checked against the Rust tests through almanac's runtime and a recording tracker. A missing or non-list `surfaces` is malformed at parse, as in Rust ([#59](https://github.com/technicalpickles/brined-almanac/pull/59)). Not matched: the `bugsink:` in the key is a constant event field (see go-touch-points.md) |
| 13 | `providers` and `main` | 465 + 61 / 231 + 98 | everything | all of the above | done, with the providers in `wiring` and the binary in `cmd/brined-almanac` on almanac's `app.Almanac`, `sync-check` and `cutover [--apply]` as its own verbs. Checked against the Rust tests in `src/providers.rs`, `tests/providers.rs`, `tests/private_only.rs` and the `bugsink_client_from` case in `tests/bugsink.rs`, through lookup functions. Live is `Setting.Switches.Mode == effect.Live`, which is Rust's rule. Not matched: bad config fails startup with an error and exit 1 instead of a panic; the binary sets `ALMANAC_READ_ONLY=1` when the environment leaves it unset, per the ADR, so it is never live, and `cutover --apply` refuses, until that is `0`; `LogTracker` prints the body through `hostile/reveal`; its title is quoted with Go's `%q`, which escapes some characters differently from Rust's `{:?}`; and an unknown `cutover` flag gets the usage error and not "takes only --apply" (see go-touch-points.md) |
| 14 | skift tracker and the `task:` route to it | 465 + 61 in `providers` and `main` (shared with row 13), `ProjectTargets` in `routing` / `tests/skift_tasks.rs`, `tests/providers.rs` | routing, providers | none | done. `SKIFT_ADDRESS` puts upstream's `skift.NewTracker` on the tasks side, behind `routing.ProjectTargets`, and `sync-check` reads through `skift.NewClient`. Checked against the Rust tests through a fake skift, and by hand on a throwaway skift 0.6.0: a host-state finding filed to its project and was completed on recovery, and a read-only run wrote nothing (2026-12-26). Not matched: `sync-check` asks for a label no node carries, because upstream's Go client has no one-page read; a skift failure reads `listing nodes: skift ...` and not `skift ... listing nodes`; under `ALMANAC_READ_ONLY` the startup line says `mode=dry-run`, since Rust has no such switch |
| 14a | security-alerts files nothing while its node is open, and dates its delivery ids by UTC day so a closed node files again | `src/workflows/security_alerts.rs` (`Tick::skip_filed`, `Tick::findings`), `src/skift_nodes.rs` (`open_titles`) | security-alerts | none. Upstream exports `skift.Client` | done. With `SKIFT_ADDRESS`, the scan reads each project's open `almanac` nodes through upstream's `skift.Client` (`securityalerts/skift.go`, `Tick.SkipFiled`) and dates its delivery ids; without it the ids stay undated. A dry or read-only run reads skift and writes nothing. Checked against the Rust tests' cases through a fake skift (`internal/skiftgraph`), and by `compare`, which gives both sides the same open and archived projects. Run against a real skift on 2026-12-26 (a throwaway one): Go and Rust agreed on missing, archived, open, held, blocked, claimed, done and cancelled nodes, on paging, and on failures. Not matched: a skift failure reads `listing the nodes of <project>: listing nodes: skift ...`; and Go asks for skift's default page size where Rust asks for 100. Both read every page |
| 14b | bugsink-issues filing to skift (`BUGSINK_ISSUES_DESTINATION=skift`), its delivery ids, and reading linked nodes | `Destination` in `src/workflows/bugsink_issues.rs`, `linked` in `src/skift_nodes.rs` | bugsink-issues, row 14 | row 14. Upstream exports `skift.Client` | gap, by decision, to port after cutover. Prod leaves the variable unset. Go refuses to start with it set to `skift`, because it would file on GitHub without a word |
| 15 | transcript `At` full-shape check and offset-to-Z (brined-almanac#3), the `no_id` skip count (brined-almanac#5) and per-scan timing | `At::parse` and `Skipped.no_id` in `src/transcript.rs`, `Timed` in `src/workflows/timed.rs` | transcript | none | done. `transcript.ParseAt` accepts and spells what `At::parse` does, `Skipped.NoID` is counted and printed, and each scan logs `workflow scan finished` (`brine/timed.go`). Go's one-shot commands such as `backfill` log that line too (to stderr, as plain text) where Rust logs it only in the daemon, and we accept that. The daemon startup line (brined-almanac#78) is ported with row 14. Rust is the spec ([ADR 0001](adrs/0001-port-to-go-alongside-rust.md)). `compare` carries no transcripts (its Rust probe scans an empty directory) and compares no log lines, so `docs/divergences.md` has no row |

Out of scope: `puller/`, `checks/` and `scripts/` are shell and stay shell. `tiers.toml`, `hosts.toml` and `classes.toml` are shared by both implementations. `almanac.toml` is shared except for `listen`, which Go takes from `almanac.go.toml` (ADR 0002).

## Upstream

`go.mod` pins upstream almanac's `main` at `30fbb87` as a pseudo-version, with no `replace` and nothing carried on top. The Go library has no tagged release. A change can be carried on a fork or through a `replace` to try it and prove it by running it (ADR 0001), and is then listed under "Carried changes" in `go-touch-points.md`.

- **`Resolve` effect.** Every Go tracker implements it, and host-state decides it for a check that recovered or a host whose reports resumed, as Rust does. The taskwarrior tracker's `Resolve` returns an error, so closing a task needs the skift side (row 14), which is wired.
- **Hyphenated workflow names.** The pinned upstream accepts them ([steading-ai/almanac#36](https://github.com/steading-ai/almanac/pull/36)). Go uses Rust's names.
- **Open:** whether the engine package is meant to be imported from outside the module.

Issue [#35](https://github.com/steading-ai/almanac/issues/35) is open on steading-ai/almanac.

## Parity status

Each unit above passed its ported Rust tests. Whether the whole binary behaves as Rust's does is tracked in [go-port-parity-plan.md](go-port-parity-plan.md). As of [#59](https://github.com/technicalpickles/brined-almanac/pull/59), `compare` replays 22 recorded events through both sides and compares runs, effects, filed bodies and tracker keys. As of [#60](https://github.com/technicalpickles/brined-almanac/pull/60), `compare` reports 0 of 22 disagreeing. It had reported 14, every one on the workflow name alone (`host-state` against `host_state`), and none on a body or a key. Go now uses Rust's names and scan order. `compare` also covers run keys, resolves and all three scans. With security-alerts asking skift (row 14a) it reports 0 of 38 disagreeing, and [divergences.md](divergences.md) lists none (2026-12-26). Write paths, the persistent store and live traffic are not compared yet.

## Order rationale

- Leaves first (0 to 3), so every later unit has something real to import.
- Rules before workflows (4, 5, 6, 7), because the workflow tests mostly exercise these rules.
- Step 8 sits where its decision (shell out to `task`) was made, not at the end.
- `providers` and `main` last, since they only choose between the pieces above.
