# Vision

brinestead is my software factory: the way my work gets done, written down and running. It keeps my projects moving between bursts of attention. It was called brined-almanac until [the rename](brinestead-rename.md). That is still the name of the almanac program inside it, and of the state it keeps.

Building is only part of a factory. Noticing that something needs doing, deciding whether it's worth model time, getting it reviewed and keeping it running are the rest. So this is not a single interface that replaces working with an agent directly, and it is not work with no person in it. It takes the processes that software does well and can be defined well, and leaves the thinking with me.

It composes engines it doesn't own. [almanac](https://github.com/steading-ai/almanac) watches things I care about and files what changed. [skift](https://github.com/steading-ai/skift) holds the backlog. [mill](https://github.com/steading-ai/mill) and farmhand claim work from it on model time I'm not using. brinestead says which of these run, where, what they may spend and how I operate them ([ADR 0005](adrs/0005-brinestead-composes-the-factory.md)).

## The problem

I work in bursts. Since 2026-09-01, busy days have run 20 to 50 Claude Code sessions and four to seven thousand assistant messages. Quiet stretches follow, like the first half of October, when most days had fewer than a thousand. A burst is usually one or two days long, and the quiet after it is usually about three days; the [2026-11-08 review](reviews/2026-11-08-work-pattern-review.md) has the shape. Of 149 five-hour usage windows in that period, 31 had more than 2,000 assistant messages, and most of those ran the full five hours. On 2026-10-26, 25 parallel sessions used up a window in 1.1 hours and a session stopped with its work committed but not pushed.

Between bursts, nothing moves, and these things go stale.

- **The backlog.** Taskwarrior holds 928 pending tasks as of 2026-11-08. 603 of them have not changed in 30 days or more, and 29 projects have pending tasks and no task activity in 60 days. Some are already done, because a later burst fixed the problem without knowing a task existed. Others never come up again, because a burst starts without knowing what is open in the repo it's working in.
- **Parked work.** A session parks its state in a `.parkinglot/` handoff so a later session can resume it. As of 2026-11-08 there are 242 handoffs across my checkouts, 167 of them older than 30 days and 5 touched in the last week, and new handoffs go to the vault from that day on. Most of that work was captured somewhere else before it was parked, as a task, a branch, or a merged pull request. Some was not, and nothing tells the two apart.
- **Open source.** I maintain public repositories with open issues and pull requests from other people, and I have about 50 open issues and pull requests on other people's projects. A maintainer's question waits for an answer I don't know is due. An upstream fix lands, and the workaround I wrote for it stays in my code.
- **My own tools, on more than one machine.** cq, my Claude plugins and dotfiles run at home, at work and on the dev VM, and other people contribute to some of them. Nothing tells one machine what the others pushed. On 2026-11-08 the cq checkout on this Mac was ten weeks and 69 commits behind its own origin, which another machine and an outside contributor had moved, and the cq binary beside it was newer than the checkout. The risk is a fix made twice, or a bug kept in an installed copy for months after its source fixed it.
- **Lessons.** A burst in one project finds a gotcha and fixes it there. Other projects that have the same problem keep it until a burst happens to hit it again. On 2026-10-18 I reviewed a week of my own sessions for friction by hand and found items that had cost time in up to 16 sessions each. Nobody had done that review before, and nothing repeats it.
- **Running services.** In October a service stopped after a reboot and stayed down for six days with nothing alerting. A plugin was enabled in config but never ran. Pull requests merged before CI finished, and some of them merged on red.
- **Repositories.** Repos I am not working on go weeks without a dependency update, including ones that are deployed and still in use.
- **Ops and security work.** On 2026-11-07, 13 of my repositories had 286 open Dependabot alerts. 103 were on jeweler, which is retired. dotfiles, cq and pickled-claude-plugins, which I use every day, had 34 between them. Nothing turns an alert into work I've planned, so it waits until a burst happens to land in that repository.

Hosts are worse, because no alert exists. The clearest case is a few WordPress sites I host on a droplet. On 2026-10-20, eight of eMudhra's intermediate certificate authorities turned out to have recoverable private keys. I checked every container on the droplet by hand. Nearly all of them still trusted the compromised chains, and WordPress ships its own CA bundle, so patching the OS wasn't enough. While I was orienting for that fix, I found that one of the sites had been compromised. Webshells first ran on 2026-08-31, and on 2026-09-14 its web root was replaced with an SEO-spam dropper. The site had returned HTTP 500 for weeks, and nothing reported it. The fix took two days and left six follow-up plans, among them hardening, a database upgrade, and base images on a Debian release past end of life with no CA fix. None of that work was on the backlog until the advisory made me look.

I don't need more output during bursts. I need the work to keep going between them, instead of waiting for the next burst.

## The thesis

brined-almanac is a steady lane under the bursts. It is two systems that meet at the backlog.

**Almanac files the work.** Its workflows read transcripts, the forge, the backlog, and the services, decide in code what deserves a response, and file it as a node in the backlog. They make no model calls, so they cost nothing against my usage limits and run all the time. When something needs judgment or repair, almanac files that as a node too, and says what it needs.

**Workers do the work.** A worker claims ready nodes from the backlog and moves them forward on capacity I am not using, under the budget rule below. Mostly that means continuing what a burst left unfinished, from a parked handoff or an open node through to a pull request. It also judges what code can't decide and makes small repairs. The worker writes what it found back onto the node, and that change is an event almanac can act on. A worker is a slot with a [contract](workflows.md#the-worker-contract), not one program: today it is farmhand, my own Claude process run on a timer, and later it could be [mill](https://github.com/steading-ai/mill), Steading's runner for skift nodes, or both. In these docs a worker always means the thing that claims nodes, never almanac's `Worker` agent profile.

Neither side calls the other. Almanac never starts an agent, and a worker never files a finding of its own; it only works the nodes it claims. [ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md) records why, decided 2026-12-08: if every part of the platform carries its own agent harness and sandbox, agent work becomes the agent version of callback hell. One loop over one backlog is simple and still capable.

Upstream's [vision](https://github.com/steading-ai/almanac/blob/main/docs/vision.md) describes almanac as how things outside the plan get into it, and it names vulnerability response as the same shape of problem as broken dependency updates. Here the plan is the backlog. Ops and security work that nobody scheduled, like an open advisory on a deployed app, is exactly what should get in.

Everything upstream's [core principles](https://github.com/steading-ai/almanac/blob/main/docs/core-principles.md) say still holds. Behaviour is code, inference is the last resort, hostile text is a type, and almanac reports while the repository decides.

## The backlog

The backlog is [skift](https://github.com/steading-ai/skift), the task graph from Steading, the same family of projects as almanac. Until the move, it is taskwarrior, and every workflow that files today files there or to a GitHub issue.

skift gives both sides what they need. Almanac files a finding as a node in the target's project, and an `Ask` as a node that only a person can take, which agents can't claim. A worker asks for the ready set, claims one node with a lease, and releases it when it stops. Two workers can't hold the same node, and a node blocked on another waits. Upstream's skift tracker ([steading-ai/almanac#42](https://github.com/steading-ai/almanac/pull/42)) and `Resolve` effect ([#33](https://github.com/steading-ai/almanac/pull/33)) carry the writes, and every node almanac files has an `almanac-key:` label, so a rerun never files it twice.

The move is a one-shot import, [dotfiles#152](https://github.com/technicalpickles/dotfiles/pull/152), which maps each taskwarrior project to a skift project and gives the tasks almanac filed the same `almanac-key:` label the tracker looks for. It runs once skift is up on picklelab.

A workflow that only writes goes through almanac's `Tracker` trait and never knows where its finding lands. A workflow that reads the backlog, such as task-reconciler, reads skift directly. This almanac serves one operator with one backlog, and an interface over the read side would have one implementation.

## The budget rule

Workers draw on the same five-hour window I do. Every worker applies this rule before it claims anything. Almanac never needs it, because it makes no model calls. It is part of the worker contract, so any worker that runs unattended has to ask it.

A worker run spends nothing when either of these is true:

- It is waking hours and I am in a burst. Waking hours are about 07:00 to 24:00 US Eastern, and mornings start slowly.
- Any session is working, whether or not I am at the keyboard.

The exception is capacity that is about to expire. When the window resets soon and much of it is unused, a worker may spend it, because that capacity is lost anyway. Start with simple numbers and tune them from what happens:

- **In a burst** means a session I started wrote to its transcript in the last 30 minutes.
- **Working** means any session, mine or a worker's, wrote to its transcript in the last 5 minutes.
- **About to expire** means more than half the window is unused and it resets in less than 90 minutes.
- **Likely free** and **likely mine**, decided 2026-11-08, are a prior from the hour-of-day histogram of 2026-09-01 to 2026-11-08. The day has two humps: messages peak at 09:00 to 11:00 and again at 20:00 to 21:00, with a trough from 13:00 to 17:00 and nothing from 04:00 to 06:00. Weekday afternoons from 13:00 to 17:00 and every night from 23:00 to 07:00 are likely free. Mornings from 08:00 to 12:00 and evenings from 18:00 to 22:00, and weekend mornings especially, are likely mine. The prior tilts the starting numbers, so a worker run in a likely-free hour may start sooner after the last transcript write. It never overrides the burst and working checks.

farmhand applies these numbers from `budget.toml` at the repository root, as idle minutes per window of hours, and logs each decision to `ticks.jsonl` so they can be tuned from what happens. The [almanac-runner runbook](runbooks/almanac-runner.md#tuning-the-budget-rule) covers changing them.

Bursts are short. From 2026-09-01 to 2026-11-08 there were 10 runs of burst days (2,000 assistant messages or more), the median run was a day and a half, the median quiet gap between runs was 3 days, and the longest was 18 days. A worker therefore has about three days to move a handoff before the next burst, and that burst lands in a different project more often than not, since a burst day touches six or seven projects. The resurfacer, which tells the next burst what is open where it lands, pays off sooner than worker speed does.

Each input is observable today.

- **Window use and reset time.** A headless `claude -p --output-format stream-json --verbose` run emits a `rate_limit_event`. Its `unifiedWindows.five_hour` field carries `utilization`, from 0 to 1, and `resetsAt`. The statusline JSON carries the same numbers as `rate_limits.five_hour`. Before a run starts, the loop has only its last reading, or a one-line probe on a small model.
- **Whether something is working.** A session that is working writes to its transcript under `~/.claude/projects/`.
- **Waking hours.** The clock.

## Work continues between bursts

When a burst ends, its work usually isn't finished. It's parked in a handoff, left as open nodes, or sitting in a pull request with review comments. Almanac files each of those as a node, and the worker loop picks them up on capacity I'm not using, until the work is done or it needs me.

- **What it picks up.** Ready nodes in repositories I've declared fair game, unless a node is labelled `mine`. That covers almanac's findings, resumable parked handoffs, which already say what comes next, and follow-ups on the loop's own pull requests, such as review comments and failing checks.
- **How far it goes.** As far as the work goes. It writes code, runs the tests, and opens or updates a pull request. The limits are the budget rule, the runner's isolation, and the repository's rules, which still decide what merges.
- **When it stops.** When the window runs out, a burst starts, or it reaches a decision only I can make. It writes its state onto the node and releases the claim, the same way my own sessions park, and the next window picks up from there. A burst that starts in the same repository finds that node first.
- **Less stays mine.** Every stop that needs me records why: a deploy, a host, a sign-in, a decision, or a stale handoff. Those reasons get counted each week, and the common ones become nodes to give workers a safe way through that step. The set of things only I can do should shrink over time.
- **Who does the work.** Any worker that keeps the contract. Today that is farmhand, a headless Claude Code session started by a timer on the almanac-runner VM, an isolated OrbStack VM with its own credentials ([the design](superpowers/specs/2026-12-06-almanac-runner-vm-design.md)). Each tick takes a GitHub App token narrowed to the one repository it works, so its name on a pull request tells me a worker wrote it. The App is installed only on fair-game repositories ([the design](superpowers/specs/2026-12-07-almanac-github-app-design.md)).

## Small steps

Some steps are small enough that a workflow takes them itself, with no model. Examples are bringing a pull request's branch up to date with main, or rerunning a CI job that failed for a reason unrelated to the change.

A small step goes through almanac's closed set of effects, like everything else a workflow does. Updating a branch is a `Push`, which commits a checked patch to the pull request's own branch. The forge refuses the patch if the branch moved after the check. Rerunning CI has no effect yet. The narrow version is one rerun per commit, only for a failure code classifies as infrastructure, with an `Attest` that says it reran. It goes to upstream as a proposal, so other people building on almanac can say whether they need it too.

A step that needs a model, such as resolving a merge conflict, is not a small step. Almanac files it as a node, and a worker takes it under the budget rule. Merging a pull request is never a small step. The repository's rules merge.

## Where output goes

Everything almanac files goes to the backlog. That covers findings, ops actions with no pull request, decisions only I can make, and work for a worker. A finding about a public repository goes there too, since the backlog is private and a finding may carry transcript or task text.

One workflow still files GitHub issues: bugsink-issues, which files Brent's tool failures on pickleclaw and brineworks, and closes the loop with Bugsink when an issue closes. Issues there were the alert and the worker's queue at the same time. After the move to skift the backlog is both, so whether those issues stay is an [open question](open-questions.md). A GitHub issue earns its place only when someone besides me and my workers needs to see the finding. Nothing ever files to a public repository.

Both destinations sit behind almanac's `Tracker` trait, the interface that carries a workflow's `File`, `Ask` and `Resolve` effects. A router picks between them by target. Almanac's record of effects is the contract between a workflow and its tracker. Dry runs print it, and a different tracker could apply it later.

## What it is not

- **Not a merge bot.** It reports. Branch protection and the repository's own rules merge.
- **Not the backlog.** skift is, and taskwarrior until the import. Almanac files into the backlog and reads it.
- **Almanac is not a worker runner.** It never starts an agent. Workers live in brinestead too, and they claim work from the backlog.
- **Not a closer on a model's word.** It closes a node when code confirms the evidence, and a worker may go looking for that evidence. A model's opinion that a task is done never closes it, which is upstream's principle 4, ["a model can veto, never approve"](https://github.com/steading-ai/almanac/blob/main/docs/core-principles.md). Every close carries its evidence, so I can review it and reopen a mistake.
- **Not a chat surface.** No Telegram alerts. Someone else's front end can read the backlog.
- **Not a reason to hit the limit.** If directed work ever stops because a worker spent the window, the budget rule is wrong.

## What success looks like

- A burst ends with work parked, and the next burst finds it moved forward: a pull request opened or updated, or a node that names the decision it's waiting on.
- A task that a later burst fixed is closed, or flagged as probably done, within a day.
- A burst in a repository starts with the open nodes and parked handoffs that matter there.
- A parked handoff whose work was never captured anywhere else is reported before it is forgotten.
- A maintainer's question on one of my upstream issues gets an answer within days, and an upstream fix leads to deleting my workaround.
- A service that stops is reported before I notice it.
- Deployed repositories stay current without my attention.
- An open security alert on a deployed, active, or maintained repository has a fix merged, or a node, by the end of its severity's window.
- Directed work never runs into the usage limit because of something a worker did.
