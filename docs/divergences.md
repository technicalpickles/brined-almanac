# Divergences between the Go port and Rust

Parity contract item 1 ([go-port-parity-plan.md](go-port-parity-plan.md)) says `compare` shows zero unexplained differences. This file is where each accepted difference is explained. `compare/divergences_test.go` reads the table below and checks it against `compare/testdata/compare.golden`:

- A difference in the golden file that no row covers fails the test.
- A row that matches no difference in the golden file fails the test, so a fixed divergence has to leave this file.

Each open divergence below has its rows, and a section with a `Status:` line and an `Owner:` line. The one left is behaviour Rust has and Go still has to port, so its rows leave when the port lands. CI runs `compare --rust BIN --expect compare/testdata/compare.golden`, which passes only when a fresh Rust build gives exactly the golden report. So a new difference fails CI, and so does one that goes away with its row still here.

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
```

Each id needs a section below with a `Status:` line and an `Owner:` line. The test checks that.

## DV-ALERTS-SKIFT: Go's security-alerts does not ask skift what is open

When tasks go to skift, Rust files nothing for a repository whose node is still open or whose project is archived, and dates each delivery id by UTC day so a node closed too early comes back the next day. Go has no skift side yet. It files over an open node when the alert set changes, and never files the same set twice. Without skift the two agree, which the `without-skift` case shows.

- **Status:** known gap, to port once Go files to skift (units G5 and G7). Porting plan rows 14 and 14a.
- **Owner:** Go, `securityalerts/` and `brine/securityalerts.go`.
