# Divergences between the Go port and Rust

Parity contract item 1 ([go-port-parity-plan.md](go-port-parity-plan.md)) says `compare` shows zero unexplained differences. This file is where each accepted difference is explained. `compare/divergences_test.go` reads the table below and checks it against `compare/testdata/compare.golden`:

- A difference in the golden file that no row covers fails the test.
- A row that matches no difference in the golden file fails the test, so a fixed divergence has to leave this file.

Each open divergence below has its rows, and a section with a `Status:` line and an `Owner:` line. All three are behaviour Rust has and Go still has to port, so a row leaves when its port lands. CI runs `compare --rust BIN --expect compare/testdata/compare.golden`, which passes only when a fresh Rust build gives exactly the golden report. So a new difference fails CI, and so does one that goes away with its row still here.

Fixture text is not quoted here. The gaps are described by structure, and the fixtures are named so you can open them under `compare/fixtures/`.

## Machine-readable table

One row per difference class and case set. Columns: `id | signature | cases`. Cases are comma separated. The signature is the difference line from the golden file. A `runs:` line is reduced so it carries no fixture text, and nothing else is dropped:

- Every run on both sides keeps its workflow and result, so an extra or missing run changes the signature.
- A failed run keeps `reason#` and the first 8 hex digits of the SHA-256 of the quoted reason as the golden file prints it. The reason can quote fixture values, so the doc holds only the hash, and a different reason changes the signature. When a row goes stale after a reason change, read the new reason in `compare.golden` and decide whether it is still the same divergence.
- Every effect keeps its kind and target and drops its title, so an extra, missing or retargeted effect changes the signature.

A line that starts `scan N` is about the Nth scan of a case under `compare/fixtures/scan/`, and is reduced the same way. A finding that only one side has is named by its delivery id. A payload difference names the fields and never their values.

```divergences
DV-ALERTS-SKIFT | scan 1 found: go only "scan:security-alerts/coverage@3dfb0fc4640c" | scan/security-alerts/already-open-or-archived
DV-ALERTS-SKIFT | scan 1 found: go only "scan:security-alerts/example/one@a5b36f809ffe" | scan/security-alerts/already-open-or-archived, scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 1 found: go only "scan:security-alerts/example/two@ee6e7e3199fe" | scan/security-alerts/already-open-or-archived
DV-ALERTS-SKIFT | scan 1 runs: rust (no run), go "security-alerts" ran [file to "task:one"]; "security-alerts" ran [file to "task:two"]; "security-alerts" ran [file to "task:brined-almanac"] | scan/security-alerts/already-open-or-archived
DV-ALERTS-SKIFT | scan 1 found: go only "scan:security-alerts/coverage@414a6339db60" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 1 found: rust only "scan:security-alerts/coverage@414a6339db60~2026-11-10" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 1 found: rust only "scan:security-alerts/example/one@a5b36f809ffe~2026-11-10" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 2 found: go only "scan:security-alerts/coverage@414a6339db60" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 2 found: go only "scan:security-alerts/example/one@a5b36f809ffe" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 2 found: rust only "scan:security-alerts/coverage@414a6339db60~2026-11-10" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 2 found: rust only "scan:security-alerts/example/one@a5b36f809ffe~2026-11-10" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 3 found: go only "scan:security-alerts/coverage@414a6339db60" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 3 found: go only "scan:security-alerts/example/one@a5b36f809ffe" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 3 found: rust only "scan:security-alerts/coverage@414a6339db60~2026-11-11" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 3 found: rust only "scan:security-alerts/example/one@a5b36f809ffe~2026-11-11" | scan/security-alerts/refiles-on-another-day
DV-ALERTS-SKIFT | scan 3 runs: rust "security-alerts" ran [file to "task:one"]; "security-alerts" ran [file to "task:brined-almanac"], go (no run) | scan/security-alerts/refiles-on-another-day
DV-HOST-KEY | run key: rust "host-state=mac.gh-auth", go "host-state=mac.gh-auth.2026-11-10T14:50Z" | host.state.finding/check-critical
DV-HOST-KEY | run key: rust "host-state=picklelab.gh-auth", go "host-state=picklelab.gh-auth.2026-11-10T14:50Z" | host.state.finding/check-dotted-project
DV-HOST-KEY | run key: rust "host-state=mac.disk", go "host-state=mac.disk.2026-11-10T14:50Z" | host.state.finding/check-warning
DV-HOST-KEY | run key: rust "host-state=mac.stale", go "host-state=mac.stale.2026-11-10T14:29Z" | host.state.finding/stale-since
DV-HOST-KEY | scan 1 finding "box/timer/2026-11-11T11:00Z" payload: outage is rust only | scan/host-state/check-recovers-and-breaks-again
DV-HOST-KEY | scan 1 finding "box/timer/2026-11-11T11:00Z" run key: rust "host-state=box.timer", go "host-state=box.timer.2026-11-11T11:00Z" | scan/host-state/check-recovers-and-breaks-again
DV-HOST-KEY | scan 3 finding "box/timer/2026-11-11T14:30Z" payload: outage is rust only | scan/host-state/check-recovers-and-breaks-again
DV-HOST-KEY | scan 3 finding "box/timer/2026-11-11T14:30Z" run key: rust "host-state=box.timer", go "host-state=box.timer.2026-11-11T14:30Z" | scan/host-state/check-recovers-and-breaks-again
DV-HOST-KEY | scan 4 finding "box/stale/2026-11-11T12:00Z" payload: outage is rust only | scan/host-state/reports-stop-and-resume
DV-HOST-KEY | scan 4 finding "box/stale/2026-11-11T12:00Z" run key: rust "host-state=box.stale", go "host-state=box.stale.2026-11-11T12:00Z" | scan/host-state/reports-stop-and-resume
DV-HOST-RECOVERY | ingest: rust "queued", go "rejected" | host.state.finding/recovered, host.state.finding/resumed
DV-HOST-RECOVERY | run key: rust "host-state=mac.gh-auth", go (none) | host.state.finding/recovered
DV-HOST-RECOVERY | runs: rust "host-state" ran [resolve to "task:brined-almanac"], go (no run) | host.state.finding/recovered, host.state.finding/resumed
DV-HOST-RECOVERY | run key: rust "host-state=mac.stale", go (none) | host.state.finding/resumed
DV-HOST-RECOVERY | scan 2 found: rust only "box/stale/ok/2026-11-11T12:00Z" | scan/host-state/check-recovers-and-breaks-again
DV-HOST-RECOVERY | scan 2 found: rust only "box/timer/ok/2026-11-11T12:30Z" | scan/host-state/check-recovers-and-breaks-again
DV-HOST-RECOVERY | scan 2 runs: rust "host-state" ran [resolve to "task:homelab"]; "host-state" ran [resolve to "task:homelab"], go (no run) | scan/host-state/check-recovers-and-breaks-again
DV-HOST-RECOVERY | scan 3 found: rust only "box/stale/ok/2026-11-11T12:00Z" | scan/host-state/check-recovers-and-breaks-again
DV-HOST-RECOVERY | scan 8 found: rust only "box/stale/ok/2026-11-11T13:00Z" | scan/host-state/reports-stop-and-resume
DV-HOST-RECOVERY | scan 8 runs: rust "host-state" ran [resolve to "task:homelab"], go (no run) | scan/host-state/reports-stop-and-resume
DV-HOST-RECOVERY | scan 9 found: rust only "box/stale/ok/2026-11-11T13:00Z" | scan/host-state/reports-stop-and-resume
```

Each id needs a section below with a `Status:` line and an `Owner:` line. The test checks that.

## DV-HOST-RECOVERY: Go never says a host check recovered

Rust's scan reports a check that has been ok for an hour (`recovered`) and a host whose reports have been current for an hour (`resumed`), and the run resolves what that outage filed. Go's scan finds neither, and its parser rejects both kinds. So with Go, a task for a check that fixed itself stays open until someone closes it.

- **Status:** known gap, to port before cutover (unit G6, with the run key below).
- **Owner:** Go, `brine/hoststate.go` and `brine/hoststate/`.

## DV-HOST-KEY: Go keys a host-state run by the finding, not the outage

Rust's payload has an `outage` field (`<host>.<check>` or `<host>.stale`), and the run key is that field. Go has no such field and uses `subject`, which carries the time the outage began. What Go files is the same. The outage key is what a Resolve looks up earlier filings by, so recovery needs it.

- **Status:** known gap, to port with DV-HOST-RECOVERY (unit G6).
- **Owner:** Go, `brine/hoststate.go` and `brine/hoststate/`.

## DV-ALERTS-SKIFT: Go's security-alerts does not ask skift what is open

When tasks go to skift, Rust files nothing for a repository whose node is still open or whose project is archived, and dates each delivery id by UTC day so a node closed too early comes back the next day. Go has no skift side yet. It files over an open node when the alert set changes, and never files the same set twice. Without skift the two agree, which the `without-skift` case shows.

- **Status:** known gap, to port once Go files to skift (units G5 and G7). Porting plan rows 14 and 14a.
- **Owner:** Go, `securityalerts/` and `brine/securityalerts.go`.
