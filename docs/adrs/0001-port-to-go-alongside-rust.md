# 1. Port to Go, alongside the Rust

## Status

Accepted as exploration, 2026-12-08. Rust stays in service, and there is no cutover date. **Paused 2026-12-16.**

The port follows upstream's `go-rewrite` branch, and upstream's plan has moved on from it. The [Steading wiki](https://github.com/steading-ai/wiki/blob/main/pages/almanac.md#direction) says almanac will be rewritten in Go against the other components, with each workflow its own binary talking to a small core over Connect-RPC, and that no work has started on it. `go-rewrite` is a different design, a Go DSL that one engine interprets, and its last feature work was on 2026-11-07. More porting now would likely be redone.

While it's paused, no new Go work starts. What exists stays, with its tests and the check against a Rust build in CI, so it doesn't rot. A change to Rust that the check covers still gets its Go match, and any other is recorded as a gap. Resume when upstream starts the new core, and plan the port against that one.

The cutover question came due when skift became the backlog ([ADR 0003](0003-almanac-files-work-workers-claim-it.md)), because the skift tracker would otherwise be wired twice. Rust wins for now on the record, not on taste. The skift tracker exists only in upstream's Rust `main` ([steading-ai/almanac#42](https://github.com/steading-ai/almanac/pull/42), [#43](https://github.com/steading-ai/almanac/pull/43)). Upstream's `go-rewrite` has `Resolve` (`engine/resolve.go`) but no skift tracker, has no pull request, and on 2026-12-08 was 116 commits ahead of `main` and 10 behind. Cutting over now means porting the skift tracker to Go upstream first, and it moves the one service everything else waits on onto an engine whose surface is still moving.

So the skift tracker and the router change land in Rust only, and the Go side records them as a gap in [porting-plan.md](../porting-plan.md). The port keeps going as exploration: `compare`, read-only, its own ports and database (ADR 0002).

Revisit when upstream merges `go-rewrite` into `main`, if it does. Until then brined stays on Rust. At that point the gap is a port of one tracker, not a design question.

## Context

brined-almanac is built on [steading-ai/almanac](https://github.com/steading-ai/almanac) (formerly ivy/almanac, which redirects), pinned in `Cargo.toml` at `b8bdefa`. almanac is being rewritten in Go on the `go-rewrite` branch of that repository, recorded in its [ADR 0002](https://github.com/steading-ai/almanac/blob/go-rewrite/docs/adrs/0002-go-and-a-workflow-model.md). In that design a workflow is no longer Rust code. It is a checked data model built by a Go DSL, and an engine interprets it. The branch had no pull request and was 115 commits ahead of upstream's `main` when this ADR was written. On 2026-11-12 it was still 115 ahead and 0 behind, with no pull request and no tags, so the Go port is not on upstream's `main`, which is still Rust and whose tip is this repo's pin. Like the Rust pin, it has no tracker `Resolve` effect. That effect exists only in open PRs ([ivy/almanac#33](https://github.com/steading-ai/almanac/pull/33), brined [#38](https://github.com/technicalpickles/brined-almanac/pull/38)).

Staying on the Rust pin works today. It leaves brined on the Rust side of a library whose author is working on the Go side. A port waits for upstream's Go surface to settle, but the work that does not depend on it can start now.

## Decision

Work on a `go-port` branch, in the same spirit as upstream's.

- **Rust stays in service, and is the spec.** Nothing on this branch changes the Rust code or the deployed service. The port carries only behaviour that is on Rust `main`; anything new lands in Rust first.
- **Own ports and own database.** The Go binary shares nothing with prod, so both can run at once. Ports and the database name are chosen when the first listener lands.
- **Read-only first.** Until cutover the Go binary runs from scans and acts on nothing. `ALMANAC_READ_ONLY=1` style refusal of every write and model call is the default.
- **Prove it by comparison.** A `compare` verb puts the Go report beside the Rust report for the same inputs. Agreement between them is the evidence a workflow has ported, not a reading of the code.
- **Port what does not need upstream first.** Pure logic with its own tests, such as `classes`, `routing`, `providers` and the host-state rules, moves before anything that needs almanac's engine.
- **Carrying changes is fine.** The default is upstream's own `go-rewrite` commits, pinned as a pseudo-version, because that keeps the port honest about what the library does today. Experimenting beats waiting: a change can be carried on a fork of steading-ai/almanac, or through a `replace` to a local clone, so it can be run and proved against `compare`, `hostilevet` and the tests before anyone asks upstream for it. Each carried change is listed in `docs/go-touch-points.md` with what it does, why, and where its upstream pull request stands, and it is dropped when upstream takes the equivalent. Josh has write access to steading-ai/almanac, so a proven change goes there as a pull request. Nothing is pushed or opened there without Josh saying so.

## Consequences

- Two implementations exist until cutover, so every behaviour change on `main` needs a matching change here or a recorded gap.
- The port can stall on upstream. Open questions to put to upstream: where `Resolve` lands (Rust only, Go only, or both), which decides when the port picks it up, and whether the Go module is meant to be imported by other almanacs.
- Module path is `github.com/technicalpickles/brined-almanac`, at the repository root, beside `Cargo.toml`.

## Options rejected

- **Stay on the Rust pin indefinitely.** Cheap now, but fixes land upstream on the Go side first, and the Rust hardening in steading-ai/almanac#26 to #32 is still in open pull requests, not on `main`. Josh has write access upstream, so a fix that matters can also go there as a pull request.
- **Port everything in one cutover.** No way to check the port while it is being written.
