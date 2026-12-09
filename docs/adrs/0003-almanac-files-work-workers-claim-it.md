# 3. Almanac files work, workers claim it

## Status

Accepted 2026-12-08. It changes [vision.md](../vision.md), [workflows.md](../workflows.md) and [roadmap.md](../roadmap.md), which were rewritten the same day to match.

## Context

Until 2026-12-08 the docs gave almanac two jobs. Watchers turned events into findings, and almanac also decided when agent work ran: it was to start workers in a sandbox, apply the budget rule, take back their patches, and push them through a GitHub App (the old M4 in the roadmap, and the `continue-work` workflow).

Practice had already split those jobs. The worker that runs today, farmhand (called almanac-work until 2026-12-08), is not part of the almanac binary. A systemd timer on the almanac-runner VM ([the design](../superpowers/specs/2026-12-06-almanac-runner-vm-design.md)) runs `scripts/farmhand-run`, which applies the budget rule from `budget.toml` and starts `claude -p /farmhand`. That worker finds its queue by listing GitHub issues labelled `almanac` and taskwarrior tasks with an `almanac_key`. Because neither of those has a way to claim an item, the worker grew its own claim state: `hold until <task uuid>` lines in comments, `.awaiting-<repo>` markers, `checks/almanac-awaiting`, and the case records `scripts/farmhand-harvest` writes.

On 2026-12-08 Josh and Ivy worked out the intended design: almanac is the event and routine system, and it integrates with whatever task or workflow system the operator uses. It makes nodes in [skift](https://github.com/steading-ai/skift), Steading's task graph, and something simple, such as Claude running `/loop` over skift's ready nodes, does the work. The worry with the other shape is that every part of the platform grows its own agent harness and sandbox, and agent work turns into the agent version of callback hell. Josh's summary of the conversation was that the task system is the abstraction, with first-party support for skift.

Upstream already has the pieces. [steading-ai/almanac#42](https://github.com/steading-ai/almanac/pull/42) files `File` and `Ask` as skift nodes, with an `Ask` as a gate that agents can't claim, and [#33](https://github.com/steading-ai/almanac/pull/33) adds the `Resolve` effect, which completes a node with its evidence. skift itself has a ready set and claims with a lease and fencing, which the 2026-11-18 trial confirmed work from inside a container. dotfiles#152 is a one-shot importer that moves the taskwarrior backlog into skift, and labels the tasks almanac filed with the same key the skift tracker looks for.

## Decision

- **Almanac files work and never starts an agent.** A workflow reads sources, applies policy in code, and files, asks, attests, or resolves through the tracker. Work that needs judgment or repair becomes a node in the backlog.
- **The backlog is the boundary.** Workers learn about work only from the backlog, and almanac learns about a worker's result only from the backlog. Neither calls the other.
- **A worker is a slot outside almanac, defined by a contract.** A worker claims a ready node, takes it to a state Josh can review, writes the result onto the node, and releases it. The contract in [workflows.md](../workflows.md#the-worker-contract) says what almanac relies on from any worker: what it may claim, the budget rule before each claim, node text treated as untrusted, no close on its own word, and its state written down before it lets go. Anything that keeps the contract can fill the slot. Today that is farmhand, the Claude process run on a timer or by hand. [mill](https://github.com/steading-ai/mill), Steading's runner for skift nodes, could fill it later; it isn't running here. The budget rule, credentials, and how many workers run at once belong to the worker, not to almanac.
- **"Worker" means the thing that claims nodes.** Almanac also has a `Worker` agent profile, a capability level for an agent almanac runs inside a workflow. These docs never mean that.
- **Skift is the backlog.** Taskwarrior is the backlog until the import runs. Workflows that only write go through the `Tracker` trait. Workflows that read the backlog, such as task-reconciler and task-resurfacer, read skift directly, because this almanac serves one operator with one backlog, and an abstraction over the read side would have one implementation.
- **External queues are sources, not backlogs.** A Dependabot alert, a failing Renovate pull request, or a Bugsink issue is an event. Almanac files a node that points at it, and the pull request or alert stays where it is.

## Consequences

- The worker-runner work in the old M4 (a Podman sandbox started by almanac, an open-pull-request effect in almanac, the budget rule in almanac's code) leaves almanac's roadmap. The runner VM and `budget.toml` already cover most of it.
- farmhand's hand-built claim state goes away once it claims from skift: the hold lines, the awaiting markers and check, and the one-worker-per-repository rule, which a skift lease enforces.
- The contract is written down before a second worker exists, so a new one is checked against it, not against what farmhand happens to do. mill, the likeliest second worker, misses the budget rule: it backs off when the model provider refuses a request and plans per-run and per-day cost caps, but nothing holds it off while Josh is in a burst.
- The tracker boundary is where almanac's guarantee about attacker-writable text ends. Inside almanac that text is a type, and the compiler keeps it away from any agent with network or credentials. A skift node only quotes it. So the contract makes a worker enforce the same line for nodes labelled `untrusted-input`, or not claim them, and that work stays a workflow step. Neither farmhand nor mill enforces it today. farmhand works those nodes anyway, comment-only, as a known gap. This is the strongest reason, found on 2026-12-08, that almanac's own Renovate repair runs inside almanac: its `Fixer` reads CI logs after package code ran, with no network at all.
- Model calls that the docs had inside almanac move to workers: task-reconciler's model veto and evidence hunt, session-friction's summary, and lesson-spread's judgment.
- Almanac's `Cargo.toml` pin (`b8bdefa`) predates both `Resolve` and the skift tracker, so the pin has to move before any of this ships. Draft [#38](https://github.com/technicalpickles/brined-almanac/pull/38) carried `Resolve` on a fork pin and is superseded by upstream's.
- The Go port mirrors the Rust trackers in `wiring/trackers.go`. Wiring skift into both doubles the work, so the skift tracker lands on whichever implementation is in service.
- Two upstream proposals were framed for almanac doing worker orchestration: the budget rule ([steading-ai/almanac#8](https://github.com/steading-ai/almanac/issues/8)) and an effect that opens a pull request ([steading-ai/almanac#9](https://github.com/steading-ai/almanac/issues/9)). Both need revisiting.

## Options rejected

- **Almanac orchestrates workers.** The docs' plan before this ADR. It makes almanac a second agent harness beside the workers that already exist.
- **Workers read GitHub issues and taskwarrior directly, as today.** It works, but neither system can claim an item, so the worker keeps rebuilding claims out of comments and marker files.
- **An abstract backlog interface for reads.** Only skift would implement it.
