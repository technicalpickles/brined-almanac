# 4. Run stock mill, one node at a time, behind a tick

## Status

Accepted 2026-12-15. It fills in how mill takes the worker slot that [ADR 0003](0003-almanac-files-work-workers-claim-it.md) left open. Nothing runs yet: no repository declares `fair_game`, and nothing calls the tick on a schedule.

## Context

mill is the likeliest worker to open pull requests from this backlog. It misses two things [the worker contract](../workflows.md#the-worker-contract) asks for. It has no budget rule, and its agent has the network and can read the worker's credentials, so it doesn't keep the untrusted-input clause.

mill's own answer to the second is a sandbox, a machine per run. That needs host roles Steading's `core` host has and nothing here does. mill also has a daemon, `mill work`, that claims whatever is ready. It can't be told to ask the budget rule first, or to leave a repository alone while another worker has it.

## Decision

- **mill runs unmodified.** `scripts/mill-tick` decides, then hands one named node to stock `mill run`. There is no fork, no patch, and no `mill work` daemon here.
- **The checks mill lacks live in the tick:** the budget rule, which repositories are fair game, one worker per repository, a time limit, and a stop after three runs that didn't end well.
- **No sandbox for now.** The boundary is the machine and the account mill runs as, so what that account can read is what a tricked agent can read.
- **mill gets its own VM and its own GitHub App,** apart from farmhand's. A second App only helps if its key lives somewhere farmhand's doesn't. Neither is in service yet.
- **`sb` comes first, and only `sb`,** with a person at the merge gate.
- **Taking untrusted input is opted into per repository.** `untrusted_input` in `tiers.toml` is a second key beside `fair_game`, so the gap is accepted by name and never by default.

## Consequences

- mill upgrades are a version bump. The tick's tests check its command line against real mill, so a changed flag shows up there. A changed exit status would not: the tests use a stand-in for that, and it was only tried by hand with real mill.
- The budget rule is asked once, before the claim. A burst that starts during a run doesn't stop it.
- The tick depends on what mill's exit status and `mill logs --follow` mean. mill exits 0 for a run that finished, waits or was parked, so the tick asks which.
- A tricked agent can use the run's GitHub token, which reaches one repository and lasts an hour at most. It can also use anything else its account can read, so that account should hold nothing else worth taking.
- The worker contract's untrusted-input clause stays unmet. Declaring `untrusted_input` accepts that. It doesn't fix it.

## Options rejected

- **Put the budget rule in mill first.** It may belong there one day, but `scripts/budget-check` already exists, and the tick proves the rule out with no change to mill.
- **`mill work` as a daemon.** It claims on its own, so the budget rule and the one-worker rule would both need changes in mill.
- **mill's sandbox now.** It's the better boundary. It needs a storage volume, a machine service and egress rules that no host here has.
- **farmhand's VM and App.** One tricked worker would then reach the other's credentials.

## When to revisit

Before a second repository declares `untrusted_input`, when mill's sandbox runs on a personal host, or when mill should claim its own work.
