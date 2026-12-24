# 1. Port to Go, alongside the Rust

## Status

Accepted as exploration, 2026-12-08. Paused 2026-12-16. **Resumed 2026-12-24**, and the goal is now to replace the Rust almanac with the Go one. Rust stays in service until cutover, and there is no cutover date.

The pause waited for upstream to start a different design: each workflow its own binary talking to a small core over Connect-RPC, as the [Steading wiki](https://github.com/steading-ai/wiki/blob/main/pages/almanac.md#direction) describes it. That wiki page still says no work has started on the core. Meanwhile upstream merged the Go rewrite, the design this port already follows, to `main` on 2026-12-24 ([steading-ai/almanac#56](https://github.com/steading-ai/almanac/pull/56)), with a Go skift tracker and a guide for moving deployments to it (`docs/cutover.md` upstream). Both reasons to wait are gone: the port follows upstream's `main`, and the skift tracker no longer has to be ported upstream first. Revisit if work starts on the Connect-RPC core.

**Rust behaviour is frozen until cutover, except for bug fixes.** Every new behaviour on Rust widens the gap the port has to close. A bug fix on Rust that the check against a Rust build covers gets its Go match in the same change, and any other is recorded as a gap in [porting-plan.md](../porting-plan.md).

Taskwarrior will be dropped from the Go port in a later change, since prod files to skift. Until then its tracker's `Resolve` fails with an error instead of reporting a task closed.

## Context

brined-almanac is built on [steading-ai/almanac](https://github.com/steading-ai/almanac) (formerly ivy/almanac, which redirects), pinned in `Cargo.toml` at `b8bdefa`. almanac is being rewritten in Go on the `go-rewrite` branch of that repository, recorded in its [ADR 0002](https://github.com/steading-ai/almanac/blob/go-rewrite/docs/adrs/0002-go-and-a-workflow-model.md). In that design a workflow is no longer Rust code. It is a checked data model built by a Go DSL, and an engine interprets it. The branch had no pull request and was 115 commits ahead of upstream's `main` when this ADR was written. On 2026-11-12 it was still 115 ahead and 0 behind, with no pull request and no tags, so the Go port is not on upstream's `main`, which is still Rust and whose tip is this repo's pin. Like the Rust pin, it has no tracker `Resolve` effect. That effect exists only in open PRs ([ivy/almanac#33](https://github.com/steading-ai/almanac/pull/33), brined [#38](https://github.com/technicalpickles/brined-almanac/pull/38)).

Staying on the Rust pin works today. It leaves brined on the Rust side of a library whose author is working on the Go side. A port waits for upstream's Go surface to settle, but the work that does not depend on it can start now.

## Decision

The port lands on `main` as ordinary pull requests. Until the pause it was built on a `go-port` branch.

- **Rust stays in service, and is the spec.** The port changes neither the Rust code nor the deployed service. It carries only behaviour that is on Rust `main`, which is frozen except for bug fixes (see Status).
- **Own ports and own database.** The Go binary shares nothing with prod, so both can run at once. Ports and the database name are chosen when the first listener lands.
- **Read-only first.** Until cutover the Go binary runs from scans and acts on nothing. `ALMANAC_READ_ONLY=1` style refusal of every write and model call is the default.
- **Prove it by comparison.** A `compare` verb puts the Go report beside the Rust report for the same inputs. Agreement between them is the evidence a workflow has ported, not a reading of the code.
- **Port what does not need upstream first.** Pure logic with its own tests, such as `classes`, `routing`, `providers` and the host-state rules, moves before anything that needs almanac's engine.
- **Carrying changes is fine.** The default is upstream's own `main` commits (`go-rewrite` commits before the pause), pinned as a pseudo-version, because that keeps the port honest about what the library does today. Experimenting beats waiting: a change can be carried on a fork of steading-ai/almanac, or through a `replace` to a local clone, so it can be run and proved against `compare`, `hostilevet` and the tests before anyone asks upstream for it. Each carried change is listed in `docs/go-touch-points.md` with what it does, why, and where its upstream pull request stands, and it is dropped when upstream takes the equivalent. Josh has write access to steading-ai/almanac, so a proven change goes there as a pull request. Nothing is pushed or opened there without Josh saying so.

## Consequences

- Two implementations exist until cutover, so every behaviour change on `main` needs a matching change here or a recorded gap.
- The port can stall on upstream. Open questions to put to upstream: where `Resolve` lands (Rust only, Go only, or both), which decides when the port picks it up, and whether the Go module is meant to be imported by other almanacs.
- Module path is `github.com/technicalpickles/brined-almanac`, at the repository root, beside `Cargo.toml`.

## Options rejected

- **Stay on the Rust pin indefinitely.** Cheap now, but fixes land upstream on the Go side first, and the Rust hardening in steading-ai/almanac#26 to #32 is still in open pull requests, not on `main`. Josh has write access upstream, so a fix that matters can also go there as a pull request.
- **Port everything in one cutover.** No way to check the port while it is being written.
