# 3. Almanac files work, workers claim it

## Status

Accepted 2026-12-08. It changes [vision.md](../vision.md), [workflows.md](../workflows.md) and [roadmap.md](../roadmap.md), which were rewritten the same day to match.

## Context

Until 2026-12-08 the docs gave almanac two jobs. Watchers turned events into findings, and almanac also decided when agent work ran: it was to start workers in a sandbox, apply the budget rule, take back their patches, and push them through a GitHub App (the old M4 in the roadmap, and the `continue-work` workflow).

Practice had already split those jobs. The worker that runs today, almanac-work, is not part of the almanac binary. A systemd timer on the almanac-runner VM ([the design](../superpowers/specs/2026-12-06-almanac-runner-vm-design.md)) runs `scripts/almanac-work-run`, which applies the budget rule from `budget.toml` and starts `claude -p /almanac-work`. That worker finds its queue by listing GitHub issues labelled `almanac` and taskwarrior tasks with an `almanac_key`. Because neither of those has a way to claim an item, the worker grew its own claim state: `hold until <task uuid>` lines in comments, `.awaiting-<repo>` markers, `checks/almanac-awaiting`, and the case records `scripts/almanac-harvest` writes.

On 2026-12-08 Josh and Ivy worked out the intended design: almanac is the event and routine system, and it integrates with whatever task or workflow system the operator uses. It makes nodes in [skift](https://github.com/steading-ai/skift), Steading's task graph, and something simple, such as Claude running `/loop` over skift's ready nodes, does the work. The worry with the other shape is that every part of the platform grows its own agent harness and sandbox, and agent work turns into the agent version of callback hell. Josh's summary of the conversation was that the task system is the abstraction, with first-party support for skift.

Upstream already has the pieces. [steading-ai/almanac#42](https://github.com/steading-ai/almanac/pull/42) files `File` and `Ask` as skift nodes, with an `Ask` as a gate that agents can't claim, and [#33](https://github.com/steading-ai/almanac/pull/33) adds the `Resolve` effect, which completes a node with its evidence. skift itself has a ready set and claims with a lease and fencing, which the 2026-11-18 trial confirmed work from inside a container. dotfiles#152 is a one-shot importer that moves the taskwarrior backlog into skift, and labels the tasks almanac filed with the same key the skift tracker looks for.

## Decision

- **Almanac files work and never starts an agent.** A workflow reads sources, applies policy in code, and files, asks, attests, or resolves through the tracker. Work that needs judgment or repair becomes a node in the backlog.
- **The backlog is the boundary.** Workers learn about work only from the backlog, and almanac learns about a worker's result only from the backlog. Neither calls the other.
- **Workers are a loop outside almanac, and the target worker is mill.** A worker claims a ready node, takes it to a state Josh can review, writes the result onto the node, and releases it. [mill](https://github.com/steading-ai/mill) is Steading's worker: it claims ready skift nodes with a lease, runs a versioned workflow of gated steps, keeps a ledger of each run, and completes the node with its result. almanac-work is the stand-in until mill runs this work, and then it becomes a mill workflow. The budget rule, credentials, and how many workers run at once belong to the worker, not to almanac.
- **"Worker" means the thing that claims nodes.** Almanac also has a `Worker` agent profile, a capability level for an agent almanac runs inside a workflow. These docs never mean that.
- **Skift is the backlog.** Taskwarrior is the backlog until the import runs. Workflows that only write go through the `Tracker` trait. Workflows that read the backlog, such as task-reconciler and task-resurfacer, read skift directly, because this almanac serves one operator with one backlog, and an abstraction over the read side would have one implementation.
- **External queues are sources, not backlogs.** A Dependabot alert, a failing Renovate pull request, or a Bugsink issue is an event. Almanac files a node that points at it, and the pull request or alert stays where it is.

## Consequences

- The worker-runner work in the old M4 (a Podman sandbox started by almanac, an open-pull-request effect in almanac, the budget rule in almanac's code) leaves almanac's roadmap. The runner VM and `budget.toml` already cover most of it.
- almanac-work's hand-built claim state goes away once it claims from skift: the hold lines, the awaiting markers and check, and the one-worker-per-repository rule, which a skift lease enforces. Once it is a mill workflow, its wrapper, its timers, and almanac-harvest's case records go too: mill owns the claim loop, a run's state, and its result with provenance.
- mill has no budget rule. It waits and retries when the model provider refuses a request, and its roadmap plans per-run and per-day cost caps, but nothing stops it spending while Josh is in a burst. The budget rule has to land in mill before mill can replace almanac-work.
- Model calls that the docs had inside almanac move to the loop: task-reconciler's model veto and evidence hunt, session-friction's summary, and lesson-spread's judgment.
- Almanac's `Cargo.toml` pin (`b8bdefa`) predates both `Resolve` and the skift tracker, so the pin has to move before any of this ships. Draft [#38](https://github.com/technicalpickles/brined-almanac/pull/38) carried `Resolve` on a fork pin and is superseded by upstream's.
- The Go port mirrors the Rust trackers in `wiring/trackers.go`. Wiring skift into both doubles the work, so the skift tracker lands on whichever implementation is in service.
- Two upstream proposals were framed for almanac doing worker orchestration: the budget rule ([ivy/almanac#8](https://github.com/steading-ai/almanac/issues/8)) and an effect that opens a pull request ([ivy/almanac#9](https://github.com/steading-ai/almanac/issues/9)). Both need revisiting.

## Options rejected

- **Almanac orchestrates workers.** The docs' plan before this ADR. It makes almanac a second agent harness beside the one the loop already is.
- **Workers read GitHub issues and taskwarrior directly, as today.** It works, but neither system can claim an item, so the worker keeps rebuilding claims out of comments and marker files.
- **An abstract backlog interface for reads.** Only skift would implement it.
