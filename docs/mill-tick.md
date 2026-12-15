# mill-tick

`scripts/mill-tick` decides whether [mill](https://github.com/steading-ai/mill) may take one security finding off the backlog, and with `--run` it hands that one node to stock `mill run`. It's off: no repository in `tiers.toml` declares `fair_game`, and nothing runs it on a schedule. No real run has happened yet.

Without `--run` it prints its decision and reads skift, nothing more. The refusal reasons are in the script (`refusal` and `busy`).

## What it doesn't protect against

There is no sandbox, by choice. mill runs as it is on its `main`.

- **The agent can read the GitHub token.** mill reads the token from a file in `$CREDENTIALS_DIRECTORY`. The tick passes mill an allowlist of variables and `--env-mode strict`, so neither the token nor that path is in the agent's environment. The agent runs as the same account, though, so it can find and read the file, and everything else the account can read. The token reaches one repository and lasts an hour at most.
- **The agent has the network.** With the point above, mill doesn't meet the untrusted-input clause of [the worker contract](workflows.md#the-worker-contract). Every security finding counts as untrusted input, so mill takes nothing until a repository declares both `fair_game` and `untrusted_input`, and declaring the second one accepts this gap.
- **The budget rule is asked once**, before the claim. A burst that starts during a run doesn't stop it.

## Before a first real run

1. The `dependency-alerts` workflow is on `main` at `mill/workflows/dependency-alerts`. It comes from [its own pull request](https://github.com/technicalpickles/brined-almanac/pull/108), which merges first. Without the directory `--run` stops before it mints a token.
2. That version of the workflow is pushed to mill's store, and the store (`mill serve`) is running. mill takes the steps from the store and the steps' scripts from the checkout, so push again when the directory changes. The tick can't tell when the two differ.
3. `mill` is on `PATH`, `MILL_SIDECAR` is the absolute path of its built sidecar, and Claude is logged in for the account.
4. skift answers on a unix socket on that host: `$SKIFT_SOCKET`, or `/run/skift/skift.sock`. mill doesn't use skift's `address` setting. The tick checks that the node behind that socket is the one it judged.
5. The repository's skift project has the repository's name, and its `vcs_url` is the repository on GitHub. mill opens the pull request there.
6. The GitHub App and `scripts/github-app-token` grant what a push and a pull request need. Today the token can write issues and only read code and pull requests, so the run would fail at its `pr` step.
7. The transcripts directory (`ALMANAC_BUDGET_TRANSCRIPTS`) holds transcripts. With none, the tick refuses to guess that nobody is working.
8. The repository declares `fair_game` and `untrusted_input`, with the gap above accepted.

## Time limits

| Limit | Value | Why |
| --- | --- | --- |
| One run | 4 hours | Holds one pass of every step at its own timeout. The tick adds up the workflow's timeouts and refuses to start if they don't fit. Retries and revisions can still run into the limit. |
| Token renewal | every 40 minutes | The token lasts an hour, and mill rereads the file each time it uses it. The new file replaces the old one in one step. |
| Token age | 55 minutes | If renewal keeps failing, the run is stopped. |
| Bad runs of one node | three | A run that was killed, failed, or ended with the node still open and unblocked is a bad run. The next tick would resume it, so after three the tick refuses the node. |

A run that stops at the workflow's gate is a good one: mill exits, the node is blocked until a person answers, and a later tick resumes it. If a newer finding for the repository turns up first, that one is taken instead and the older run stays where it was.

To let a node past the three-run limit, move `ticks.jsonl` aside once you know why it failed. A new finding for the same repository starts from zero.

## When a tick is stopped

On SIGTERM, SIGINT or SIGHUP, and at either time limit, the tick stops mill, waits up to 30 seconds for it, and then stops whatever mill left behind. Further signals don't interrupt that. mill needs the help: at `a9e2626` it dies on SIGTERM at once, and its steps run in process groups of their own and keep going. Under systemd, use `KillMode=mixed` and a `TimeoutStopSec` of at least a minute, so the tick gets to do this.

What it can't do:

- **SIGKILL, a crash or a power cut** ends the tick with no cleanup. If mill is still alive, it carries on with no time limit and a token that isn't renewed. mill and its steps hold the tick's lock, so no second tick starts while they live, and the next one after that removes the token directory. A process that closed the files it inherited doesn't hold the lock.
- **On macOS, a process can get away** if it starts and its parent exits between two looks at the process list, 5 seconds apart. On Linux orphans are handed to the tick, so they stay in sight.
- **Anything another daemon started**, like a container, isn't a child of mill and isn't stopped.
- **The lease on the node stays** until it expires, 15 minutes by default. Until then the node isn't ready, and ticks refuse the repository.

## The log

`~/.local/state/brined-almanac/mill/ticks.jsonl` (or under `$ALMANAC_MILL_LOG_DIR`). Every tick that gets as far as opening it writes one `tick` line with its `decision`: `skip`, `none`, `take`, `locked`, `interrupted` or `error`, and why. A usage error, or a log directory other accounts can use, only goes to stderr.

A tick that takes a node to run also writes:

- `start`, just before mill starts. A `start` without an `outcome` is a tick that was killed outright.
- `outcome`: `done`, `waiting` (blocked, normally on the gate), `unfinished`, `failed`, `killed`, or `not started` when a check or the token failed first. mill exits 0 for the first three, so the tick reads the node to tell them apart.
