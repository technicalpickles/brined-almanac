# Roadmap

Milestones are named by what becomes possible, not by dates. [vision.md](vision.md) says why the work exists, and [workflows.md](workflows.md) describes each workflow. Anything deferred is here with the milestone it belongs to.

## M0: Running on the Mac

**Done 2026-11-08.** Went live at 19:53Z and filed the 10 previewed issues from transcripts the puller fetched. The [runbook](runbooks/prod-on-the-mac.md) records the first deploy.

tool-failures runs all the time instead of when I remember to run it. [The prod design](superpowers/specs/2026-11-06-prod-on-the-mac-design.md) has the details.

- A Docker Compose stack with the almanac, its Postgres store, and a puller that fetches fresh OpenClaw transcripts from picklelab
- Prod secrets from a 1Password vault
- A runbook for deploying and checking the stack

**Done when** tool-failures files from transcripts the puller fetched, with no hand pulls, and the main checkout is a dev checkout again.

## M1: Filing to taskwarrior, starting with what costs most

A workflow can file a finding that no pull request closes. Every "next" workflow needs this, so it comes first. The first two workflows on it are the cheapest ones that catch the costliest problems: open security alerts, and services that stop. A service down for six days and a site returning 500 for seven weeks cost more than anything else in [vision.md](vision.md), and neither needs a model.

- A taskwarrior `Tracker` in `src/taskwarrior.rs`. [Designed 2026-11-08](superpowers/specs/2026-11-08-taskwarrior-tracker-design.md)
- A router in `src/routing.rs` that sends a finding to a GitHub issue or to taskwarrior, by the rule in [vision.md](vision.md) "Where output goes"
- The container as a second replica of my task history on the taskchampion sync server picklehome already runs on picklelab, which my Mac already syncs to. It keeps its own taskwarrior replica, so nothing shares the SQLite file. A `client_id` names a task history, not a device, so the container uses the same `client_id` and encryption secret as the Mac, read from the same 1Password item, and the server's allowlist does not change. Corrected 2026-11-08: an earlier version of this bullet said to allowlist a new client UUID, which would have started an empty second history
- An `almanac_key` user-defined attribute on each task, holding its delivery key. The tracker checks its replica for the key before filing, so a rerun or a lost store doesn't file the same finding twice. The close effect and the daily list of closes find tasks by the same key. My `.taskrc` defines the attribute through dotfiles
- Tier declarations, done in [`tiers.toml`](../tiers.toml) and [`src/tiers.rs`](../src/tiers.rs), with `local/tiers.toml` for private repositories nothing public names ([workflows.md](workflows.md) "Repository tiers"). security-alerts is the first workflow that reads them. [Designed 2026-11-08](superpowers/specs/2026-11-08-tiers-and-security-alerts-design.md)
- security-alerts, for deployed, active, and maintained repositories: a task when an alert is still open past its severity's window. [Designed 2026-11-08](superpowers/specs/2026-11-08-tiers-and-security-alerts-design.md)
- Checks in the Nagios plugin convention for units that should be running and for site status, collected into each host's host-state report over pull. Done for picklelab 2026-11-11 ([the design](superpowers/specs/2026-11-10-picklelab-host-state-design.md) records what was measured)
- The WordPress droplet on the tailnet, with a fenced key for its report
- service-down, reading those reports. Folded into host-state on 2026-11-11, which already files every check a host reports ([workflows.md](workflows.md) "service-down")
- A dead-man's-switch check, "age of last successful run", for the scheduled jobs on picklelab and the Mac, almanac's own puller and daemon included. Silent failures were the top pick when the pain points were ranked on 2026-11-08. Done for the Mac 2026-11-10 and for picklelab's timers 2026-11-11 ([the design](superpowers/specs/2026-11-10-host-state-design.md))

**Where it stands, 2026-11-11.** Everything above is live except the WordPress droplet. security-alerts has been filing since 2026-11-09, and host-state files for the Mac and picklelab. The droplet is what finishes M1.

**Done when** every overdue security alert on those repositories is on a task for its repository, a stopped unit, a site that stops returning 200, or a scheduled job past its maximum age becomes a task within an hour, and running any scan again files nothing new.

## Side track: errors go to an error tracker

**Done 2026-11-10.** Deployed at `cddfe0a`. The first scan after the deploy found 26 Bugsink issues, left all 26 unchanged, and had no errors.

This came out of M1 and isn't one of its bullets. tool-failures kept filing a duplicate issue per day, and fixing that inside the filer meant building fingerprints, first and last seen, and resolve and regress, with GitHub issue markers as the database. That is an error tracker, so [the program plan](superpowers/plans/2026-11-09-error-tracker.md) adopted Bugsink instead. Bugsink owns grouping and issue state, and almanac files and closes the loop.

- Brent's failed tool calls ship to Bugsink as one event each ([#16](https://github.com/technicalpickles/brined-almanac/pull/16)), and a `cutover` verb resolved in Bugsink what GitHub had already closed ([#17](https://github.com/technicalpickles/brined-almanac/pull/17))
- bugsink-issues, which files a GitHub issue for each unaddressed Bugsink issue ([#18](https://github.com/technicalpickles/brined-almanac/pull/18)) and dates it by event time, falling back to ingest time when retention has evicted the events ([#24](https://github.com/technicalpickles/brined-almanac/pull/24)). It replaced tool-failures
- Closing an almanac issue resolves or mutes its Bugsink issue ([#19](https://github.com/technicalpickles/brined-almanac/pull/19), [#20](https://github.com/technicalpickles/brined-almanac/pull/20)). Muted counts as addressed
- The farmhand worker ranks reports by the last real tool error ([#22](https://github.com/technicalpickles/brined-almanac/pull/22)) and may comment with proof but not close ([#21](https://github.com/technicalpickles/brined-almanac/pull/21))
- Deploy and cutover take the 1Password token from Automic Vault, so a deploy works with the Mac locked ([#23](https://github.com/technicalpickles/brined-almanac/pull/23), [#25](https://github.com/technicalpickles/brined-almanac/pull/25))

Still open: the worker closes an issue as completed only after a few reviewed comment-only runs, and brineworks-server's own exceptions are in Bugsink but don't file issues yet.

## Next: skift is the backlog

Almanac files work, and workers claim it, both through one backlog ([ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md), decided 2026-12-08). Everything from M2 on reads or writes that backlog, so this comes before M2.

- Done 2026-12-08: the almanac pin moved to upstream `main` at `786756f`, which carries `Resolve` ([steading-ai/almanac#33](https://github.com/steading-ai/almanac/pull/33)) and the skift tracker ([#42](https://github.com/steading-ai/almanac/pull/42), [#43](https://github.com/steading-ai/almanac/pull/43)), in [#38](https://github.com/technicalpickles/brined-almanac/pull/38), which also has host-state close its own tasks on recovery. Deployed the same day
- Done 2026-12-08: skift running on picklelab ([picklehome#255](https://github.com/technicalpickles/picklehome/pull/255)), bootstrapped with the `technicalpickles` organization and my principal bound to the Mac's tailnet node. The Mac's CLI reaches it ([dotfiles#157](https://github.com/technicalpickles/dotfiles/pull/157)). Unchecked: that the compose stack's containers reach it as the Mac's node
- The router sends `task:` targets to the skift tracker instead of taskwarrior. Built: `SKIFT_ADDRESS` puts skift on the tasks side, under the bare project name the import uses. Live in prod since 2026-12-10: the import ran and prod.env carries `SKIFT_ADDRESS`.
- Done 2026-12-10: the skift tracker labels a node `untrusted-input` when its body quotes `Untrusted` text ([steading-ai/almanac#46](https://github.com/steading-ai/almanac/pull/46)), and the almanac pin moved to `be8e7b3` to pick it up. Nodes filed before the bump carry no label, and no worker refuses on it yet, so it changes nothing about claims until farmhand does
- The taskwarrior import, [dotfiles#152](https://github.com/technicalpickles/dotfiles/pull/152), applied once. Tasks almanac filed keep their keys as `almanac-key:` labels, so the first scan after the import files nothing new
- farmhand claims from skift with a lease, and its hold lines, `.awaiting-<repo>` markers and `checks/almanac-awaiting` go away
  - Built, off by default: `FARMHAND_SOURCE=skift` claims one node, works it, comments and releases it (brined-almanac#74)
  - Still to do: the VM's access to skift (brined-almanac#108), the [switch](runbooks/almanac-runner.md#moving-farmhand-to-skift), harvesting case records from nodes, and then removing the GitHub path with its hold lines and markers
- Decided 2026-12-08: bugsink-issues files skift nodes too, and resolve-on-close watches node completion ([workflows.md](workflows.md) "bugsink-issues" has the switch order)
  - Built, off by default: `BUGSINK_ISSUES_DESTINATION=skift` files nodes and makes resolve-on-close read nodes and GitHub issues together (brined-almanac#76)
  - Still to do, in order: switch farmhand to skift (above), set the destination to `skift` in prod.env, close the old GitHub issues with a link to their node
- Decided 2026-12-08: the skift tracker lands in Rust only, which stays in service, and the Go port records it as a gap ([ADR 0001](adrs/0001-port-to-go-alongside-rust.md))
- Decided 2026-12-24: the Go port resumes, to replace the Rust almanac. Rust behaviour is frozen until cutover, except for bug fixes ([ADR 0001](adrs/0001-port-to-go-alongside-rust.md))

**Done when** a scan files to skift, a rerun files nothing new, a worker tick claims a ready node and releases it with its result written on the node, and no workflow or worker reads taskwarrior.

## M2: An honest backlog

The backlog and the parking lot stop going stale on their own.

- task-reconciler, closing a task when a merged pull request or commit names its UUID or when a pull request or issue it cites has closed, and flagging the ones a later burst probably finished
- Closing through upstream's `Resolve` effect, which landed on 2026-12-06 ([steading-ai/almanac#33](https://github.com/steading-ai/almanac/pull/33)) after the proposal in [steading-ai/almanac#6](https://github.com/steading-ai/almanac/issues/6). The skift tracker completes a node with the evidence as its result
- task-reconciler reading skift directly, not through an interface over the backlog, since there is one backlog
- A daily task that lists what the reconciler closed
- parked-handoffs, sorting each handoff older than a week into captured, resumable, or orphaned, reading the vault's parked-sessions folder, the legacy `.parkinglot/` files, and project-type memory files
- left-behind, reporting unpushed commits, orphan branches, dirty trees and idle worktrees per repository, loud at first and tuned from the counts it keeps
- own-upstream, reporting the other direction for maintained-tier repositories: a checkout behind its origin, origin branches with work this machine has never seen, contributions by others, and installed plugin and binary copies behind their source. cq's checkout was ten weeks behind its origin on 2026-11-08
- Shared evidence code for all three: merged pull requests, cited files that changed, commits that mention a task or a branch, branches that still exist
- session-friction's weekly counts, which are SQL over cq and need no model, once cq can serve a reader while another process indexes
- A read-only mount of `~/github.com`, the vault, and `~/.claude/projects/*/memory/` in the prod stack

**Done when** a task with conclusive evidence is closed within a day with that evidence attached, a task with weaker evidence is flagged instead, every handoff older than a week is sorted, a repository with unpushed work for a week has a task saying so, and a maintained-tier checkout that falls a week behind its origin, or an installed copy that falls behind its source, has a task saying so too.

## M3: Bursts start informed

A session starts with what is open in its repository.

- task-resurfacer, ranking open tasks and resumable handoffs per repository
- Its weekly burst-orphans list: tasks the last burst created that nothing has touched since. Third of the three top picks on 2026-11-08, after silent failures and dormant projects
- A SessionStart hook that reads the list almanac wrote and shows it, including own-upstream's line for maintained-tier repositories, so a burst starts by pulling

**Done when** a session in an active repository opens with its open tasks and resumable handoffs, the list reflects M2's reconciling, and the week after a burst has a burst-orphans task per project that created any.

## M4: Work continues between bursts

Work a burst left unfinished keeps going on capacity I'm not using. Almanac's part is to file that work as nodes. Everything that runs a model is a worker's job ([ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md)).

Already in place:

- The runner: farmhand on the isolated almanac-runner VM, one systemd timer per fair-game repository ([the design](superpowers/specs/2026-12-06-almanac-runner-vm-design.md), [#69](https://github.com/technicalpickles/brined-almanac/pull/69))
- The budget rule's idle windows in `budget.toml`, applied by `scripts/budget-check` with each decision logged to `ticks.jsonl` ([#70](https://github.com/technicalpickles/brined-almanac/pull/70))
- A GitHub App, minting a one-hour token narrowed to the repository each tick works ([#72](https://github.com/technicalpickles/brined-almanac/pull/72), [#75](https://github.com/technicalpickles/brined-almanac/pull/75)). It is installed on fair-game repositories, and later on maintained-tier repositories for M5

Still to build, in the worker contract and the workers:

- The rest of the budget rule: the about-to-expire exception, from a probe that reads `unifiedWindows.five_hour` from a headless `claude -p` run, and the likely-free and likely-mine prior from the 2026-11-08 histogram
- Burst detection by repository, with the repository taken from each message's `cwd`, then tool-call paths, rather than the transcript's project field, and eval-harness sessions excluded by their `/private/tmp` project path, so a burst in one repository stops only that repository's worker
- mill opening and updating pull requests, with an App token. farmhand stays comment-only
- `park` writing portable handoffs: branch pushed, work in progress committed, repository-relative paths

mill replaces farmhand's runner. farmhand is a skill that investigates a report and a homemade runner around it. The skill stays and becomes a mill workflow, and the timers, the claim state and `scripts/farmhand-harvest` go away. In order:

1. farmhand claims from skift, which gets its queue to where mill can take it. After that its runner gets fixes and no new features, so opening pull requests is mill's job.
2. mill proves itself on `sb` dependency alerts, with a person at the merge gate. `scripts/mill-tick` asks the budget rule for it, before each claim and not during a run. It also needs a host of its own and a GitHub App of its own ([ADR 0004](adrs/0004-run-stock-mill-behind-a-tick.md)).
3. The farmhand skill becomes a mill workflow: the skill as a skill step, its "cannot tell" and "needs a decision" endings as gates, its case record as the run's result. A case can end with no commit, so the workflow needs an ending without a pull request. It also needs the transcripts, which are most of farmhand's evidence. Both workers then run the same past cases.
4. farmhand's timers stop once mill's verdicts on those cases are as good.

Neither worker keeps the untrusted-input clause of [the worker contract](workflows.md#the-worker-contract) today, and the move doesn't fix that by itself.

Still to build, in almanac:

- parked-handoffs filing a node for each resumable handoff in a fair-game repository, so a worker claims it like any other node
- Nodes for follow-ups on workers' own pull requests: review comments and failing checks
- task-reconciler's evidence hunt: a node asking for a proof, and the reconciler running the proof's checks when the worker writes one
- session-friction's summary and lesson-spread's judgment, filed as nodes for a worker
- lesson-spread, finding repositories where a recorded lesson applies and has not been applied

**Done when** a handoff I park at the end of a burst has a pull request opened from it before my next burst, that burst starts from the node the worker left, a worker's proof closes a task code alone couldn't, a session-friction summary runs in a window that would otherwise expire, and four weeks pass with no directed session stopping on a usage limit because of a worker.

## M5: Open source doesn't wait

Threads on public repositories get answered between bursts. The GitHub App workers use already exists.

- github-notifications, a source that reads my GitHub notifications for both workflows below. It needs only a classic token scoped to `notifications`, so it can ship ahead of M4 for public repositories, and private ones follow once the App is installed on the maintained tier and can read them
- oss-maintained, for outside issues and pull requests on maintained-tier repositories
- oss-contributions, triggered by notifications on the issues and pull requests I opened on other people's projects, with a slower scan of them as the backstop
- A convention that a workaround names its upstream issue in a comment

**Done when** a maintainer's reply on one of my upstream issues becomes a task within a day, and an upstream fix names the workaround it makes deletable.

## M6: Services watched

Almanac reports problems in running services and deployed repositories.

- More checks: container images, CA packages, releases past end of life, and site checksums
- picklehome's watchdogs rewritten as checks one at a time, each retiring its timer and Telegram alert
- merged-on-red, with CI queue time and runner count, deploy-drift, skill-drift, and credential-expiry as a scan of agent transcripts for authentication errors. Its host check was tried in M1 on 2026-11-10 and dropped: the broker approves by launcher, so a check launchd runs can't see what an agent session sees ([the host-state design](superpowers/specs/2026-11-10-host-state-design.md) has the measurement)
- deployed-upkeep: Renovate on deployed-tier repositories, then repairing what breaks under the budget rule, by mill taking a node per broken pull request once a worker meets the untrusted-input clause ([workflows.md](workflows.md#deployed-upkeep))
- container-logs, once brineworks logs each call
- eval-queue, running queued plugin evals in likely-free hours under the budget rule

**Done when** the eMudhra survey I did by hand would have come from host-state reports, and a picklehome watchdog has retired in favour of its check.

## Not yet placed

- **Moving the host to picklelab.** Not scheduled. Almanac lives on the Mac because its most valuable inputs are Mac-local: parked handoffs in my checkouts, my Claude Code transcripts, which the budget rule and session-friction read, and my memory files. If the Mac turns out to be the wrong host, the move is the Mac pushing reports of those inputs, the way a push host sends its host-state report, and picklelab running almanac.
- **The budget rule upstream, and a pull-request effect.** Proposed upstream as almanac features ([steading-ai/almanac#8](https://github.com/steading-ai/almanac/issues/8), [steading-ai/almanac#9](https://github.com/steading-ai/almanac/issues/9)) while the plan had almanac running workers. Under [ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md) both belong to the worker loop, so revisit them: the budget rule may still help anyone running agents on a personal subscription, but as part of a worker loop, not of almanac.
- **A rerun-CI effect.** Proposed upstream ([steading-ai/almanac#7](https://github.com/steading-ai/almanac/issues/7)) so other builders can weigh in. Building it waits until deployed-upkeep in M6 runs into flaky CI.
- **Usage signals for tiers.** Dormant was the second of the three top picks on 2026-11-08, but computing it from commits and tasks would misread a deployed thing in daily use. It waits on knowing what says "in use" per repository: Brent receiving messages, cq being invoked, a site serving requests. See [open questions](open-questions.md).

## Deliberately unscheduled

- **Merging pull requests.** The repository's rules merge. See [vision.md](vision.md) "What it is not".
- **Closing a task on a model's word.** A model finds evidence, and code checks it. See [workflows.md](workflows.md) "Decided against".
- **Telegram alerts, filing to public repositories, dev VM transcripts, and work repositories.** See [workflows.md](workflows.md) "Decided against".
