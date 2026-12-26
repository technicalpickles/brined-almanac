# Shrinking the wrapper around mill

**Status:** spike for `brined-almanac#140`, 2026-12-26. Nothing here is built, and nothing has been posted to steading-ai. The drafts at the end wait for my read.

## What I'd do

brinestead runs stock mill 0.4.0 behind `scripts/mill-tick` ([ADR 0004](../adrs/0004-run-stock-mill-behind-a-tick.md)). Most of the tick exists for one reason: mill can't ask a question before it claims. Because of that, the tick claims by hand, so it also has to pick the node, supervise the process, and work out how the run ended.

1. **Add a command mill runs before each claim, then switch to `mill work`.** 426 lines of `mill-tick` can go. The idea is already posted as [mill #147](https://github.com/steading-ai/mill/issues/147), so the next step is a pull request.
2. **Stop copying `quick-fix`'s skills.** 374 lines can go now, with no change to mill. A later mill change that lets one workflow extend another removes about 120 more.
3. **Let a step name the only tools it gets.** 90 lines of tool names go.
4. **Let a gate quote a check's output.** 47 lines go.
5. **Resolve a workflow's scripts per workflow.** It removes little, but one worker can't serve two workflows without it.

### How the lines are counted

At brinestead `376e4e3`. For `mill-tick`, I added up the line ranges of whole functions and classes, from Python's `ast`. Workflow and skill lines are whole files or whole YAML blocks. Tests are not in the counts.

| Part of `mill-tick` | Lines | After `mill work` |
| --- | --- | --- |
| Supervising the run, the lock, the log | 303 | go |
| Picking an ordinary node, `decide`, `main` | 123 | go |
| Budget, skift reads, tiers, one worker per repo | 137 | move into the claim command, and shrink |
| Picking a security finding | 64 | wait for [a decision](#decisions-only-josh-can-make) |
| Docstring, imports, constants, blank lines | 221 | mostly go with the rest |
| **Total** | **848** | |

`mill-tick.test.sh` is another 1,496 lines, and most of it tests the 426.

mill was checked at `origin/main` `34f6480`. That is four commits past v0.4.0, none of which changes the behavior described here.

## Inventory

**Keep** means it stays in brinestead. **Upstream** means mill should do it. **Drop** means nothing needs to replace it. Several "drop" rows are only true once `mill work` does the claiming, and those say "with 1".

### `scripts/mill-tick`: before the pick

| Lines | Check or workaround | Decision | Why |
| --- | --- | --- | --- |
| 212-229, 747-753 | Budget rule, asked once before the claim. No transcripts means no run | Keep the rule, upstream the place to ask it | The rule is mine. The missing hook is what forces the rest of the tick |
| 235-245 | `SKIFT_ADDRESS` is a plain http(s) address, and no socket, project, or config file can redirect a read | Keep, smaller | The claim command reads skift too. mill already takes `skift-address` |
| 248-275 | skift's answers are JSON, lists, and complete across pages | Keep, smaller | Same |
| 145-167 | Every helper command has a timeout and a clean error | Keep, smaller | Same |
| 173-209 | `tiers.toml` parses, and says which repositories mill may work and which may bring untrusted input | Keep | My policy. mill's `project` list is where it takes effect |
| 477-494 | The log directory is private, and its files are regular files | Drop with 1 | The log goes |
| 730-742 | Only one tick runs at a time | Drop with 1 | `concurrency: 1` |
| 822-844 | `--run` needs `--repo`, `--now` is only for dry runs, `--repo` is a plain name, signals are caught | Drop with 1 | No command line left to check |

### `scripts/mill-tick`: security findings

No repository declares `untrusted_input`, so this lane can't take anything today.

| Lines | Check | Decision | Why |
| --- | --- | --- | --- |
| 278-294 | The title is exactly almanac's, and the node is well formed | Keep until decided | almanac's format, not mill's business |
| 301-302 | The finding is for the repository the token reaches | Drop with 1 | The worker's `project` |
| 303-304 | The owner is me | Drop with 1 | The worker only lists projects the App covers |
| 305-306, 326-329 | The repository declares `fair_game` and `untrusted_input` | Keep | Policy |
| 307-308 | The newest finding is open. A closed one supersedes older open ones | Keep until decided | almanac's rule |
| 309-311 | The finding's project has the repository's name | Keep until decided | almanac's rule |
| 312-315 | The project's `vcs_url` is exactly the repository | Drop | Without `--origin`, mill clones from and delivers to the project's own `vcs_url`, so the two can't differ. [mill PR 136](https://github.com/steading-ai/mill/pull/136), an open draft, also makes mill read every spelling of a URL as one repository. Covers `brined-almanac#137` |
| 317-318 | Not labelled `mine` | Keep until decided | See [what gets lost](#what-gets-lost) |
| 319-322 | Not held, leased, or blocked | Drop with 1 | skift's `ClaimNext` won't return one |
| 323-325 | Fewer than three bad runs | Upstream, in part | See [crash loops](#small-ones) |
| 333-342 | One verdict per repository | Keep until decided | |
| 358-360, 760-762 | No worker has a node in the repository | Keep, in the claim command | farmhand works the same repositories, and mill can't know about it |

### `scripts/mill-tick`: ordinary nodes

| Lines | Check | Decision | Why |
| --- | --- | --- | --- |
| 345-351 | Open nodes of every project that delivers to a repository, however the URL is spelled | Keep, in the claim command | One worker per repository needs it |
| 363-372 | A `mill-ready` node is well formed. Highest priority first, then oldest | Drop with 1 | mill filters by label, and order is skift's (mill ADR 001 and 002) |
| 378-379, 425 | The project delivers to a GitHub repository, matched strictly | Drop with 1 | mill files a gate for a project with no repository. See PR 136 above |
| 380-381 | It is the repository this tick is for | Drop with 1 | `project` |
| 382-383 | The owner is me | Drop with 1 | `project` |
| 384-385 | `fair_game` is declared | Keep | Decides which project gets a worker |
| 386-387 | Not a security finding by title | Keep, where the label is set | mill's label filter only includes |
| 388-391 | Not `untrusted-input`, not `mine` | Keep, where the label is set | Same. See [what gets lost](#what-gets-lost) |
| 392-393 | A person isn't the only one who can complete it | Drop with 1 | skift |
| 394-401 | Not held, claimed, or blocked, and ready | Drop with 1 | skift |
| 402-403 | Fewer than three bad runs | Upstream, in part | See [crash loops](#small-ones) |
| 411-412 | Nobody has a claimed node in the repository | Keep, in the claim command | |
| 413-414 | No open `mill-gate` in the repository | Keep, in the claim command | One open pull request at a time is my rule |
| 415-416 | No other started run is unfinished there | Drop with 1 | Mostly covered by the gate check. See [what gets lost](#what-gets-lost) |

### `scripts/mill-tick`: the run

| Lines | Check or workaround | Decision | Why |
| --- | --- | --- | --- |
| 440-474 | `ticks.jsonl`, and counting bad runs from it | Drop with 1 | `mill history` and `mill status` hold the record. The claim command's reason goes in `mill status` |
| 84-90, 572 | **The 100 second wait** for mill to stop and hand back its lease (`brined-almanac#115`) | Drop with 1 | systemd signals the worker directly. The unit's `TimeoutStopSec` is the only wait left, and it has to stay above mill's 90 seconds |
| 91, 500-582 | Track every process mill starts, adopt orphans, and kill what outlives it | Drop with 1 | Under the unit, `KillMode=mixed` already clears the whole cgroup. The code matters only for a run by hand on macOS |
| 588-600, 633, 816 | The workflow's scripts exist and are executable | Upstream | mill keeps a workflow's steps in its store and reads its scripts from `--workflow-dir`. See [proposal 5](#5-resolve-a-workflows-scripts-per-workflow) |
| 603-607 | mill's command line, with strict env and `--no-ask` | Drop with 1 | mill's config file |
| 617-626, 633 | A token was delivered and isn't empty | Drop with 1 | The token unit has to be up before the worker starts |
| 635-636 | `MILL_SIDECAR` points at a real file | Upstream | See [small ones](#small-ones) |
| 638-640 | mill is on `PATH` | Drop with 1 | systemd fails the unit |
| 641 | Processes can be listed | Drop with 1 | Goes with the tracking |
| 642-644 | The node is still the ready one it judged | Drop with 1 | Claim and filter are one step in `ClaimNext` |
| 645-650 | It still has `mill-ready`, and hasn't gained `mine` or `untrusted-input` | Drop with 1 | Same for `mill-ready`. See [what gets lost](#what-gets-lost) for the others |
| 112-114, 651 | An allowlist for mill's environment | Drop with 1 | The unit's environment is the allowlist, and mill has `env_mode: strict` |
| 652-654 | `mill run --dry-run` passes | Drop with 1 | mill validates its config at start |
| 82, 666-667 | A run lasts six hours at most | Drop with 1 | Steps have their own `timeout` and `retries`. PRD R-41 plans a cap per run |
| 669-671 | The token is still there, checked every five seconds | Drop with 1 | `BindsTo` stops the worker when the token unit stops |
| 118-119, 678-690 | Work out done, waiting, or parked, because `mill run` exits 0 for all of them | Drop with 1 | A worker has no exit status to read. mill documents the 0 on purpose, so it isn't worth raising |
| 693-724, 792-819 | Order it all, and always log an outcome | Drop with 1 | |

### `scripts/mill-start`

| Lines | Workaround | Decision | Why |
| --- | --- | --- | --- |
| 45-68 | Find when Claude was last used on the Mac | Keep | mill is in a VM that can't see it |
| 71-91 | OrbStack and the VM are running | Keep | `orb -m` would start a stopped VM |
| 32-36 | Send the time to the VM | Keep | Same |
| 37 | Start the tick | Drop with 1 | The worker is already up, and asks for itself |

The claim command has to keep the freshness rule from `mill-tick@.service:30`, which refuses a time sent more than five minutes ago. Otherwise a worker that is always up would claim on news that is up to 30 minutes old.

### `mill/workflows/`

| Where | Workaround | Decision | Why |
| --- | --- | --- | --- |
| `gated-quick-fix/skills/`, 374 lines | A copy of `quick-fix`'s four skills | Drop now | Byte for byte the same at v0.3.0, v0.4.0, and `main`. mill can already borrow them |
| `gated-quick-fix/workflow.yaml`, 130 of 186 lines | The same steps as `quick-fix` | Upstream | [Proposal 2](#2-borrow-quick-fix-instead-of-copying-it) |
| `gated-quick-fix/workflow.yaml:122-141`, `scripts/test` | A test step | Keep | mine |
| `gated-quick-fix/workflow.yaml:157-186` | A person closes the last gate, and mill never merges | Keep | mill ADR 009 allows a declared gate. The policy is mine, and `check-mill-gates` holds it |
| Both `scripts/clean-tree`, 18 lines each | Copies of `quick-fix`'s script | Upstream | A check's script is only looked up in `--workflow-dir`, so borrowing can't reach it. [Proposal 5](#5-resolve-a-workflows-scripts-per-workflow) |
| `dependency-alerts/workflow.yaml:67-98`, `119-145`, `249-279`, 90 lines | Long lists of denied tools | Upstream | [Proposal 3](#3-let-a-step-name-the-only-tools-it-gets) |
| `dependency-alerts/workflow.yaml:206-226` and `skills/audit-report`, 47 lines | A model session that only carries a file to the gate | Upstream | [Proposal 4](#4-let-a-gate-quote-a-checks-output) |
| `dependency-alerts/scripts/open-pr`, 98 lines | A script opens the pull request, because mill opens one with the node's own text if a skill left none (`internal/run/execute.go:933-951`) | Keep | The script also refuses text that mentions a secret alert, before anything is pushed. That part is needed whatever mill does |
| `dependency-alerts/workflow.yaml:300-346` | The gate can't tell whether the merge happened | Keep | `evidence: status` checks the forge, but then mill does the merge |
| `dependency-alerts`, everything else | The audit, and its own skills | Keep | Not a mill gap |

### `mill/vm/`

Threat model: "Mill's model today is containment, not an adversary, until it has more than one tenant."

| Where | Workaround | Decision | Why |
| --- | --- | --- | --- |
| `mill-store.service` | A store with no worker | Keep | `mill work` can run beside it as its own unit |
| `mill-tick@.service:33` | Restart the store before each run | Drop with 1 | Restart it when the checkout changes, from `mill-vm-bootstrap` |
| `mill-tick@.service:30` | Refuse an old transcript time | Keep, in the claim command | See `mill-start` above |
| `mill-tick@.service:20-27, 37-40` | Environment, and the start and stop limits | Drop with 1 | A plain service with a config file. `BindsTo` and `KillMode` move to the new unit |
| `mill-token@.service`, `scripts/mill-token` | Root mints and renews one repository's token | Keep | mill reads one token and doesn't mint another. Root holding the App key is the point |
| `nftables.conf` | The VM's firewall | Keep | mill's own sandbox (ADR 018) needs a host this isn't |
| `postgres.conf`, `mise.toml` | VM settings and pinned versions | Keep | Not workarounds |

## Proposals

### 1. Ask a command before each claim

**Extension point.** `claim_command`, as #147 describes it. Exit 0 means go, 75 means not now with the reason on stdout, and anything else means not now and is logged. It fits at the top of the claim loop, beside the check that waits out an upstream outage (`internal/run/worker.go:372-379`). The same check belongs before `reclaim()` (497-531), which resumes the worker's own runs after a restart.

**What it deletes here.** 426 lines of `mill-tick`, and `mill-start:37`. It replaces `mill-tick@.service` with a `mill work` unit of about the same size:

```yaml
project: [sb]
label: [mill-ready]
concurrency: 1
workflow: gated-quick-fix
workflow-dir: /opt/brined-almanac/mill/workflows/gated-quick-fix
claim_command: /opt/brined-almanac/scripts/mill-may-claim
```

`mill-may-claim` asks the budget rule, checks that the transcript time is fresh, and checks that nothing else is under way in the repository.

**Who else wants it.** Anyone who runs mill on a personal Claude subscription, or on the machine they work on. A shared runner could use it for a load limit or a deploy freeze.

**Checked against.**

- ADR 002 says budget and capacity would need skift's hold and focus. That sentence is about ordering work across projects. This command never sees the backlog and never picks. It says whether the worker asks at all, as `drain` does.
- A hold is the wrong tool here. skift lets only people hold, a hold parks the work for every worker, and something would have to lift it every half hour.
- ADR 001 rules out planning and prioritizing. This does neither.
- #147 is open and mine. No other issue or pull request covers it.

#### What gets lost

- **`mine` and `untrusted-input` on a `mill-ready` node.** mill's label filter can only include. The person or session that sets `mill-ready` has to check for the other two. A small `mill-ready` command could refuse.
- **The six hour limit.** Step timeouts and retries still bound a run.
- **Finishing one run before starting another, in one case.** When I answer a gate, its node is ready again. If another marked node has a higher priority, skift returns that one first. The result is two open pull requests, which is annoying and harmless.
- **Up to a minute of lag.** A claim waits up to a minute for work, so a burst can start after the command said go. The tick has a smaller version of the same gap.

### 2. Borrow `quick-fix` instead of copying it

**Now, with no mill change.** A step can name a sibling workflow's skill, as in `skill: quick-fix/commit` (ADR 016). mill's release ships its `workflows/` directory. So `mill-vm-bootstrap` can put the pinned release's `quick-fix/skills` beside ours, and `gated-quick-fix` can name them.

I tested this with mill's own loader at `34f6480`. The borrowed version loads with the same four skill digests and the same workflow version as the copy, `aded8296ed37`. mill can't tell them apart.

It deletes 374 lines. Three things to get right:

- Bring the skills only, without `quick-fix/workflow.yaml`. That workflow approves its own merge. mill skips a directory that has no `workflow.yaml`.
- Don't commit a symlink. `check-mill-gates` refuses one.
- `mill-vm-bootstrap --verify` compares the directory list with the store's (line 338), so it needs to skip the new directory.

Skill changes then arrive with a mill version bump. Today they don't arrive at all.

**Later, upstream.** 130 of `gated-quick-fix`'s 186 YAML lines are still `quick-fix`'s. The smallest fix is an `extends` that is worked out when the workflow is pushed:

```yaml
name: gated-quick-fix
extends: quick-fix
steps:
  - after: clean-tree
    name: test
    # ...
  - replace: merge
    name: merge-decision
    # ...
```

The store keeps the full list of steps, and `mill workflow show` prints it. That deletes about 120 of the 130 lines.

**Who else wants it.** mill itself. `mill-quick-fix` repeats 116 lines of `quick-fix`, and `mill-feature` repeats 319 lines of `feature`, each to add a step. A comment in `mill-quick-fix` says "a spec holds the two together".

**Checked against.** This one argues with ADR 016, which wants a workflow's whole sequence in one file. The answer is that the stored version, and what `show` prints, are still whole. My draft PR 145 says that expanding another workflow's steps at load "is neither built nor ruled out." It has no reviews or comments yet. ADR 009 isn't affected, since it already allows a declared gate. No issue asks for this.

### 3. Let a step name the only tools it gets

**Extension point.** `tools.only: [Glob, Grep, Read]` in the `claude` harness options. Today `allow` answers permission prompts and `deny` removes tools, so a read-only step has to name every tool it doesn't want. A tool added to Claude Code later is offered until someone adds it to the list. The change should fit in the sidecar's `options.ts` and `session.ts`. The Agent SDK already takes a `tools` array for this, so `only` would pass straight through.

**What it deletes here.** 90 lines in `dependency-alerts/workflow.yaml`.

**Who else wants it.** `feature`'s `gather-context` and `think` steps set `allow: [Glob, Grep, Read]`, which reads like a limit and isn't one. The review steps deny four tools by name and would miss a new one.

**Checked against.** domain-model.md says harness options belong to the harness, so mill's core doesn't change. No ADR or issue covers it.

### 4. Let a gate quote a check's output

**Extension point.** A template function beside `artifact`, such as `{{output "audit" | head 80}}`. mill already records a check's output in its activity log. `artifact` reads from skift (`internal/run/gate.go`), so the new function would read somewhere else.

**What it deletes here.** 47 lines: the `audit-report` step and its skill. It also saves a model session whose only job is to carry a file.

**Who else wants it.** Anyone whose gate asks a person to judge a test, coverage, or audit result.

**Checked against.** ADR 004 says evidence closes steps, and this only shows it. No issue covers it.

### 5. Resolve a workflow's scripts per workflow

**Extension point.** When the worker has `workflows-root`, look for a check's script in that workflow's own directory under it. Today a worker has one `workflow-dir` for every workflow it runs (`internal/run/execute.go:720`). Two workflows with different scripts can't share a worker.

**What it deletes here.** `workflow_problem`, 13 lines that are already counted in proposal 1. If a check could also borrow a sibling's script the way a step borrows a skill, both `clean-tree` copies go too, which is 36 lines.

**Who else wants it.** mill's own deployment hit this. The O2 retrospective says "the configuration had no `workflow-dir`, so `scripts/clean-tree` could not be resolved."

**Checked against.** ADR 017 puts workflow and skill bytes in the store, and sandbox.md says the store keeps a script's digest and not its bytes. Storing the bytes is the fuller fix. Looking under `workflows-root` is the smaller one. No issue covers either.

### Small ones

- **Crash loops.** A step that keeps failing parks its run. A run that ends in an error after its first step is released, and the worker can claim it again at once (`internal/run/run.go:679-681`). The comment there says this is on purpose. My three-run limit covers it today. The smallest fix is to reuse the worker's existing backoff when the same node ends that way repeatedly. I'd wait until a real loop happens before I ask.
- **The sidecar's path.** It defaults to `sidecar/dist/main.js` under the working directory. Looking beside the binary, where the release puts it, would remove `mill-tick:635-636` and `mill-tick@.service:21`. Everyone who installs from the archive needs that setting today.

## Order

| Step | Lines removed | Needs |
| --- | --- | --- |
| 1. `claim_command`, then `mill work` | 426 | mill change (#147) |
| 2a. Borrow `quick-fix`'s skills | 374 | nothing |
| 2b. `extends` | about 120 | mill change, and a yes on ADR 016 |
| 3. `tools.only` | 90 | mill change |
| 4. Quote a check's output | 47 | mill change |
| 5. Scripts per workflow | up to 36 | mill change |
| Small ones | 3 | mill change |

2a can land first, because it waits for nobody. 3 and 4 only help `dependency-alerts`, which can't run until a repository accepts untrusted input. 5 matters when one worker should run both workflows.

## Would this help almanac?

Partly.

- **The command before work starts: yes.** I asked for the same thing in [almanac #8](https://github.com/steading-ai/almanac/issues/8), now narrowed to agents almanac starts itself. The contract from #147 fits: exit 0 or 75, with a reason. If both use it, one `budget-check` wrapper serves both. mill should go first, and #8 can then point at something that works.
- **Extending a workflow: no.** almanac's workflows are Go code, so sharing is an import.
- **Not almanac at all.** `scripts/farmhand-run` already asks `budget-check` itself, and it's my script.

## Questions for Ivy

None of these block the work. Each has the answer I'd go with.

- **Does "never sees the backlog" settle ADR 002 for you?** I read the ADR as ruling out ordering, and I'd add a line to it in the same pull request. Revisit if the command ever needs to know which node is next.
- **Is a whole sequence in the store and in `mill workflow show` enough for ADR 016?** I'd say yes, because that is the version that runs. Revisit if reading a short file and a long base turns out worse than a copy.
- **Is the missing backoff after a crash about not slowing down good nodes?** I'd leave it alone until it bites.

## Decisions only Josh can make

1. **The security finding lane.** The 426 lines can only go when nothing needs the tick, and this lane still does. It has never been able to run. I recommend removing it in the same pull request that moves to `mill work`, and bringing it back as a second worker once a repository accepts untrusted input. The other choice is to keep the tick for that lane alone, and then most of the 426 stay.
2. **Whether to post the drafts below,** and with what changes.

## Drafts for steading-ai

Not posted.

### Comment on mill #147

> I looked at what this would let me drop. My wrapper is about 850 lines, and roughly half of it is only there because it has to claim for mill: picking the node, watching the process, cleaning up after it, working out how the run ended.
>
> Here's what I'd put in the PR:
>
> - `claim_command` in the config file, for `work` and `serve --work`
> - asked before each claim, and before a restarted worker picks its own runs back up
> - while the answer is no, the worker idles like it does in an upstream outage, and `mill status` shows the reason
> - a line in ADR 002 saying a command can stop the worker from asking, but can't see or order the work
>
> I left out pausing a run that's already going. That feels like a separate thing.

### Issue: Let a workflow extend another one

> I use `quick-fix` with two changes: a test step before the PR, and a last gate that waits for me. Skills are easy to share now (`skill: quick-fix/commit` works great), but I still had to copy the steps. 130 of my 186 lines are the same as `quick-fix`.
>
> `mill-quick-fix` and `mill-feature` do the same thing in this repo, with a spec to keep them matched.
>
> What if a workflow could name a base, and say what to add or replace?
>
> ```yaml
> name: gated-quick-fix
> extends: quick-fix
> steps:
>   - after: clean-tree
>     name: test
>     ...
>   - replace: merge
>     name: merge-decision
>     ...
> ```
>
> `workflow push` would expand it, so the store has the full list and `mill workflow show` prints it. ADR 016 wants the whole sequence in one file, and this does bend that. I think the stored version is the one that matters, but I could see it going the other way.
>
> mill 0.4.0

### Issue: A check's script can't be found when a worker runs two workflows

> I have two workflows, each with its own `scripts/`, and I'd like one worker to run both. Steps and skills come from the store, but a check's script is looked up in `workflow-dir`, and there's only one of those per worker. Whichever workflow it doesn't point at stops at its first check:
>
> ```
> check clean-tree: "scripts/clean-tree" is not in <workflow-dir>
> ```
>
> The O2 retro ran into a version of this too, with `workflow-dir` not set at all.
>
> When `workflows-root` is set, the worker could look in that workflow's own directory under it. Putting the scripts in the store would fix it for good, but that's a bigger change.
>
> I haven't run this with two workflows. The error is from reading `internal/check/check.go`.
>
> mill 0.4.0

### Issue: Let a step list the only tools it gets

> I have a step that should only read files, so I set `tools.allow: [Glob, Grep, Read]`. That turns out to mean "don't ask about these", and everything else is still offered. To actually limit it I had to deny about 30 tools by name, and a new Claude Code tool gets through until I notice.
>
> `tools.only: [Glob, Grep, Read]` would cover it. The Agent SDK already has a `tools` option that does this, so it could stay inside the `claude` harness.
>
> `gather-context` and `think` in `feature` look like they want this too.
>
> mill 0.4.0

### Issue: Let a gate quote a check's output

> One of my workflows runs an audit script as a check, then asks me to merge. I want the audit in the gate, but `{{artifact "..."}}` only works for a skill step. So I have a whole model session that reads a file and attaches it, just to get it there.
>
> Something like `{{output "audit" | head 80}}` would let me delete that step.
>
> mill 0.4.0

## Drafts for skift nodes

Not created. All go in the `brined-almanac` project, and each cites `brined-almanac#140`.

### 1. Borrow quick-fix's skills from the mill release

**Context.** `gated-quick-fix` carries a copy of `quick-fix`'s four skills, 374 lines, identical to the release. mill can load them from a sibling directory.

**Deliverables**

- `mill-vm-bootstrap` puts the pinned release's `quick-fix/skills` beside our workflows, without its `workflow.yaml`
- `gated-quick-fix` names `quick-fix/<skill>`, and its `skills/` directory is gone
- `--verify` accepts the new directory, and fails when the skills are missing

**Acceptance criteria**

- [ ] The store reports the same workflow version before and after
- [ ] `quick-fix` itself is not in the store
- [ ] `scripts/check-mill-gates` passes, with no symlink committed

### 2. Send the claim command to mill

**Context.** mill #147 describes `claim_command`. Blocked until Josh has posted the comment above, or decided to skip it.

**Deliverables**

- A pull request in steading-ai/mill with the command, its tests, the docs, and the line in ADR 002

**Acceptance criteria**

- [ ] The worker claims nothing on exit 75, on any other exit, and on a timeout
- [ ] It asks before resuming its own runs after a restart
- [ ] `mill status` shows the reason
- [ ] With no command set, nothing changes
- [ ] A stop during the command ends the worker promptly

### 3. Move the ordinary lane to mill work

**Context.** Blocked by node 2, a mill release that has it, and the decision on the finding lane.

**Deliverables**

- `scripts/mill-may-claim`, with the budget rule, the freshness check, and one worker per repository
- A `mill work` unit that is bound to the token unit
- `mill-start` only sends the time
- The parts of `mill-tick` that the design marks "drop with 1" are gone
- An ADR that replaces 0004

**Acceptance criteria**

- [ ] A marked node in `sb` runs to its gate, and finishes after the gate is answered
- [ ] Nothing is claimed while Claude is in use, when the time is old, or while farmhand has a node in the repository
- [ ] Stopping the token unit stops the worker, and the lease comes back
- [ ] Marking a node `mill-ready` is refused when it is labelled `mine` or `untrusted-input`

### 4. Send workflow `extends` to mill

**Context.** Blocked until the issue above is posted and the ADR 016 question is settled.

**Deliverables**

- A pull request in steading-ai/mill, with `mill-quick-fix` and `mill-feature` moved onto it
- `gated-quick-fix` moved onto it after the release

**Acceptance criteria**

- [ ] `mill workflow show` prints the full sequence
- [ ] The expanded `mill-quick-fix` and `mill-feature` have the versions they had before
- [ ] `check-mill-gates` reads the expanded workflow, so a base's self-approving gate can't slip in

The other three proposals don't need nodes until their issues are posted.
