# Divergences between the Go port and Rust

Parity contract item 1 ([go-port-parity-plan.md](go-port-parity-plan.md)) says `compare` shows zero unexplained differences. This file is where each accepted difference is explained. `compare/divergences_test.go` reads the table below and checks it against `compare/testdata/compare.golden`:

- A difference in the golden file that no row covers fails the test.
- A row that matches no difference in the golden file fails the test, so a fixed divergence has to leave this file.

Each open divergence below has its rows, and a section with a `Status:` line and an `Owner:` line. CI runs `compare --rust BIN --expect compare/testdata/compare.golden`, which passes only when a fresh Rust build gives exactly the golden report. So a new difference fails CI, and so does one that goes away with its row still here.

Fixture text is not quoted here. The gaps are described by structure, and the fixtures are named so you can open them under `compare/fixtures/`.

## Machine-readable table

One row per difference class and case set. Columns: `id | signature | cases`. Cases are comma separated. The signature is the difference line from the golden file. A `runs:` line is reduced so it carries no fixture text, and nothing else is dropped:

- Every run on both sides keeps its workflow and result, so an extra or missing run changes the signature.
- A failed run keeps `reason#` and the first 8 hex digits of the SHA-256 of the quoted reason as the golden file prints it. The reason can quote fixture values, so the doc holds only the hash, and a different reason changes the signature. When a row goes stale after a reason change, read the new reason in `compare.golden` and decide whether it is still the same divergence.
- Every effect keeps its kind and target and drops its title, so an extra, missing or retargeted effect changes the signature.

A line that starts `scan N` is about the Nth scan of a case under `compare/fixtures/scan/`, and is reduced the same way. A finding that only one side has is named by its delivery id. A payload difference names the fields and never their values.

```divergences
```

Each id needs a section below with a `Status:` line and an `Owner:` line. The test checks that. None is open.
