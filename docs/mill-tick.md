# mill-tick

`scripts/mill-tick` decides whether [mill](https://github.com/steading-ai/mill) may take one node off the backlog, a security finding or an ordinary node marked for it, and with `--run --repo <name>` it hands that one node to stock `mill run`. It only runs when started by hand: `sb` is the one repository in `tiers.toml` that declares `fair_game`, and the LaunchAgent that would run it on a schedule isn't installed. No real run has happened yet.

Without `--run` it prints its decision and reads skift, nothing more. It reads skift at `$SKIFT_ADDRESS` only, so a dry run on the Mac needs that too: `SKIFT_ADDRESS=http://<skift>:<port> scripts/mill-tick`. The refusal reasons are in the script (`refusal` and `busy` for findings, `passed_over` and `occupied` for ordinary nodes).

In the mill-runner VM, root starts it as `mill-tick@<repo>.service`, and `scripts/mill-start` on the Mac is what asks root to ([the runbook](runbooks/mill-runner.md#starting-a-tick-from-the-mac)). The unit runs it as user `mill` with `--run --repo <repo>`, and with the token that `mill-token@<repo>.service` keeps for that repository. The tick mints nothing. With `--repo` it refuses a finding for any other repository, because the token reaches that one only.

## Ordinary nodes

A security finding goes first. When none is eligible, the tick looks at the open nodes labelled `mill-ready` and takes the one with the highest priority, then the oldest. It runs the `gated-quick-fix` workflow, which opens a pull request and waits at a gate. [The design](plans/2026-12-15-mill-general-lane.md) has the reasons.

**To mark a node,** read its title and body first. They tell mill what to build, and they can end up in the pull request. Then set the label with `skift update <node> -l mill-ready`. That replaces the node's labels, so repeat `-l` for each one it already has. Only I set it, or a session I tell to. skift doesn't enforce that, and the tick can't see who set it or whether the text changed afterwards. Leave the label on until the node is done, because the tick needs it to finish the run after you answer the gate.

**Marking a node in `sb` puts it in line.** `sb` declares `fair_game`, so the next tick there may take it. Marked nodes in every other repository are passed over.

**Tests run before the pull request.** After the commit, the `test` step runs `npm ci`, the repository's `build` script if it has one, and `npm test`. If any of them fails, the output goes back to the `implement` step, which gets one more try. If it fails again, mill [parks the run](#time-limits), and there is no pull request.

**The `test` step only knows npm.** In a repository with no `package.json` at the root it fails, so the run parks. Passing would open a pull request that looks tested and isn't. `sb` is the only repository opted in and it is Node, so nothing else is supported yet. Before you opt in one that isn't, teach `mill/workflows/gated-quick-fix/scripts/test` how to test it.

**What it leaves:**

- A node in a repository that doesn't declare `fair_game = ["mill"]`. `untrusted_input` isn't needed here.
- A node that is held, blocked, claimed or not ready, that only a person can complete, or that had three bad runs.
- A node labelled `mine` or `untrusted-input`, and any security finding. Those have their own rules.
- Every marked node in a repository where a worker has a node, a mill gate is open, or another node's run started and that node is still open. To free a repository from an abandoned run, close its node.

**To see what it would do,** run a dry run. It names the node it would take, and prints the reason for every other marked node. When a finding is taken it doesn't look at marked nodes, and says so.

**What stops a merge.** mill never merges in this workflow. Its last step is a gate that only closes on an answer, and `scripts/check-mill-gates` fails without it. The agent can read a token that can merge, though, so lock `main` to yourself before you opt a repository in. The tick doesn't check that you did.

## What it doesn't protect against

There is no sandbox, by choice ([ADR 0004](adrs/0004-run-stock-mill-behind-a-tick.md)). mill runs as it is on its `main`.

- **The agent can read the GitHub token.** mill reads the token from a file in `$CREDENTIALS_DIRECTORY`, which root's token unit writes. The tick passes mill an allowlist of variables and `--env-mode strict`, so neither the token nor that path is in the agent's environment. The agent runs as the same account, though, so it can find and read the file, and everything else the account can read. The token reaches one repository and lasts an hour at most.
- **The agent has the network.** With the point above, mill doesn't meet the untrusted-input clause of [the worker contract](workflows.md#the-worker-contract). Every security finding counts as untrusted input, so mill takes no finding until a repository declares both `fair_game` and `untrusted_input`, and declaring the second one accepts this gap.
- **The budget rule is asked once**, before the claim. A burst that starts during a run doesn't stop it.

## Before a first real run

1. The checkout the tick runs from has the workflow the node gets, `mill/workflows/dependency-alerts` for a finding or `mill/workflows/gated-quick-fix` for an ordinary node. Without it, `--run` stops before mill starts.
2. This checkout's version of that workflow is pushed to mill's store, and the store (`mill serve`) is running. mill takes the steps from the store and the steps' scripts from the checkout, so push again when the directory changes. The tick can't tell when the two differ. In the mill-runner VM, `mill-store.service` pushes the checkout's workflows at each start, and each tick restarts it ([the runbook](runbooks/mill-runner.md#mills-store)).
3. `mill` is on `PATH`, `MILL_SIDECAR` is the absolute path of its built sidecar, and Claude is logged in for the account.
4. `$SKIFT_ADDRESS` is skift's address, `http(s)://host[:port]` and nothing else, and the account can reach it. Every skift read goes there, the tick's and mill's (`--skift-address`). The tick ignores `$SKIFT_SOCKET` and `$SKIFT_PROJECT`, and gives the `skift` command the checkout's empty configuration file, `mill/skift.json`, so nothing in the account's home sends a read elsewhere. mill needs a version with `--skift-address`, which came after 0.2.0 ([steading-ai/mill#106](https://github.com/steading-ai/mill/pull/106)).
5. For a finding, the repository's skift project has the repository's name. For any node, its project's `vcs_url` is the plain address of the repository on GitHub, like `https://github.com/technicalpickles/name`. mill opens the pull request there. The tick refuses a `vcs_url` with a trailing slash or in another case.
6. A token is in `$CREDENTIALS_DIRECTORY/forge-token`, for the repository named by `--repo`, and it can push and open a pull request. `mill-token@<repo>.service` in the mill-runner VM keeps one there, from mill's own GitHub App, with contents and pull requests write ([the runbook](runbooks/mill-runner.md#the-token)). With no token, or an empty one, `--run` stops before mill starts. If the token goes away during a run, the tick stops mill.
7. The transcripts directory (`ALMANAC_BUDGET_TRANSCRIPTS`) holds transcripts. With none, the tick refuses to guess that nobody is working. In the VM it holds one empty file with the time of the Mac's newest transcript, which `scripts/mill-start` sets.
8. The repository declares `fair_game`, and for findings `untrusted_input` too, with the gap above accepted.

## Time limits

| Limit | Value | Why |
| --- | --- | --- |
| One run | 6 hours | The steps before the merge gate may take 257 minutes at their own timeouts for a finding, and less for an ordinary node, so this leaves more than an hour and a half for retries. |
| Bad runs of one node | three | Each tick would resume the run, so after three that didn't end well the tick refuses the node. |

The token's renewal and age limits are the token unit's ([the runbook](runbooks/mill-runner.md#the-token)). When it can't renew, systemd stops the tick, which stops mill as below.

A run that reaches the six hours is stopped like any other ([below](#when-a-tick-is-stopped)), and the tick exits 1. Finished steps are kept. Once the lease is given back or has expired, a later tick resumes the run at the step that was cut off, with another six hours. Retries can use up the limit, and nothing checks the timeouts before a run. The test for the script does.

A run ends well when the node is closed or waits at the workflow's gate. Every other run counts as bad, whatever the cause. That includes a run you stopped, a finished run whose node skift couldn't show afterwards, and a run on a Mac that slept past a limit, because the limits go by the clock on the wall.

**If you turn a run down.** Close the pull request and delete its branch yourself, because mill's store in the VM runs without the worker that does that. Then one of these:

- **To give the work up,** close the node, then complete the gate. Until the node is closed, the tick takes no other ordinary node in that repository.
- **To try again,** restart the run while it still waits at the gate, then complete the gate. The next tick starts fresh. `mill restart` exits 1 because there is no worker to ask about the branch, but the old run is ended all the same.

  ```bash
  orb -m mill-runner -u mill bash -c '. /etc/mill-tick/skift.env; mill restart <node> --project <project> --skift-address "$SKIFT_ADDRESS"'
  ```

Don't drop the gate. A dropped gate still blocks its node, so nothing takes the node again. If its edge is removed too, the next run of the node leaves a comment and fails, and the node stays open. `mill restart` refuses a run that has failed, so drop that node and file it again.

At the workflow's gate mill exits, and the node is blocked until a person answers. Until then the tick refuses the repository, even if the backlog has a newer finding for it. An ordinary node's gate holds back other ordinary nodes there, and no finding. After the answer, a later tick resumes the run, and mill closes the node. almanac files no second finding while one is open, but if the backlog does have a newer one, the tick takes that one, and never goes back to the older node. The older node stays open with its gate answered, so close it by hand once its pull request is merged.

When a step runs out of retries, mill parks the run: it files a gate of its own that asks a person what to do, and exits 0. The node is blocked the same way, but the tick logs the run as `parked`, exits 1 and counts it as bad.

When mill can't go on with a node at all, because its project has no repository or the workflow is missing, the run fails and mill files a gate labelled `mill-blocked`. Before 0.4.0 it placed a hold. Fix the cause, then complete the gate. mill can keep its lease on the node after that until it expires, 15 minutes by default.

To let a node past the three-run limit, move `ticks.jsonl` aside once you know why it failed. A new finding for the same repository starts from zero.

## When a tick is stopped

On SIGTERM, SIGINT or SIGHUP, and at either time limit, the tick stops mill, waits up to 100 seconds for it, and then stops whatever mill left behind. Further signals don't interrupt that. A stopping `mill run` gives its step 30 seconds, kills it after that, and has a minute to give the lease back, so 90 seconds at most. The wait covers that. A second SIGTERM inside it can land while mill is giving the lease back, and then mill exits without it and the node stays held until the lease's TTL runs out. A mill that is slow to stop is waited for. One that doesn't handle the signal, like 0.2.0, ends at once and leaves its steps running in process groups of their own, and the tick stops those, which takes up to 10 more seconds. Under systemd, use `KillMode=mixed` and a `TimeoutStopSec` of at least two minutes, which fits the 100 seconds and the 10.

The tick only signals processes it can confirm are its own, by pid and start time. If it can't list processes it stops mill alone. When it can't confirm that everything stopped, it names the pids on stderr and in the log, and exits 1 even if the run was good.

What it can't do:

- **SIGKILL, a crash or a power cut** ends the tick with no cleanup. Under `mill-tick@<repo>.service`, systemd then stops what's left in the unit, and the token unit stops with it, which removes the token. Started any other way, a mill that is still alive carries on with no time limit, with the token until it expires or is removed. The lock goes with the tick, so the next `--run` isn't held up. mill's lease keeps ticks off its node and its repository for as long as mill renews it, but a run in another repository can start beside it. If only steps of a dead mill are left, the lease expires and nothing holds the next run back, so look for them after a tick was killed.
- **On macOS, a process can get away** if it starts and its parent exits between two looks at the process list, 5 seconds apart. On Linux orphans are handed to the tick, so they stay in sight.
- **Anything another daemon started**, like a container, isn't a child of mill and isn't stopped.
- **The lease on the node can stay**, if mill ended without giving it back, until it expires, 15 minutes by default. Until then the node isn't ready, and ticks refuse the repository.

## The log

`~/.local/state/brined-almanac/mill/ticks.jsonl` (or under `$ALMANAC_MILL_LOG_DIR`). The same directory holds the lock. The account can change both, so the tick refuses either one when it isn't a regular file, a FIFO included, rather than wait on it. Every tick that gets as far as opening it writes one `tick` line with its `decision`: `skip`, `none`, `take`, `locked`, `interrupted` or `error`, and why. A usage error, or a log directory other accounts can use, only goes to stderr.

A tick that takes a node to run also writes:

- `start`, just before mill starts. A `start` without an `outcome` is a tick that was killed outright.
- `outcome`: `done`, `waiting` (at the workflow's gate), `parked`, `unfinished`, `failed`, `killed`, or `not started` when a check failed first, the token's included. mill exits 0 for the first four, so the tick reads the node, and for a blocked one asks `mill logs --follow`, whose exit status is 3 for a waiting run and 4 for a parked one. Any other status is logged as `unfinished`, and no answer within 60 seconds as `failed`.

If a line in the log isn't one the tick can read, every tick that gets past the budget rule stops with exit status 1, whatever the repository, because it can't count earlier runs. A full disk or a power cut can leave a half-written line. The error names the line: delete it, and the next tick works again.
