# Workflows

The workflows brined-almanac runs or plans to run, and the workers that take what they file. [vision.md](vision.md) explains why they exist and the budget rule the worker loop follows. [open-questions.md](open-questions.md) lists the decisions still open.

Where an entry says a workflow files a task, it files a node in the backlog: a taskwarrior task today, a skift node after the import ([vision.md](vision.md) "The backlog").

Each workflow has a status:

| Status | Meaning |
|---|---|
| shipped | Runs today. |
| next | The next thing to build. |
| later | Wanted, not scheduled. |
| blocked | Waits on work somewhere else. |
| no | Decided against. The entry says why. |

## Repository tiers

A repository's tier decides which workflows watch it. Tiers are declared, and moving a repository between tiers is a one-line change. Public repositories, and private ones that something public already names, are declared in [`tiers.toml`](../tiers.toml), which [tiers.md](tiers.md) explains. Private repositories that nothing public names are declared in a gitignored `local/tiers.toml`, whose durable copy is a document in the `brined-almanac` 1Password vault, so prod gets it the same way it gets its secrets and a fresh checkout restores it with one `op document get`. That file can only add a repository to a tier that code defines. It can't define a tier or a behaviour. Inactive repositories aren't declared at all, because the rule below computes them.

Dormant stays declared, decided 2026-11-08. Commits and task activity say a thing is being developed, not that it is used: a deployed app can serve every day with no commit for a year, and 29 taskwarrior projects with no activity in 60 days include things in daily use. Computing dormant from development activity would park their tasks wrongly. What could compute it is usage signals, such as Brent receiving messages, cq being invoked, or a site serving requests. Which signals exist per repository is an [open question](open-questions.md).

| Tier | What it is | What watches it |
|---|---|---|
| dormant | Not being worked on and not deployed, like an iOS app on hold. | Nothing. Its tasks are marked as parked, so they don't count as stale. |
| deployed | Running somewhere and in use, but not being developed, like a hobby web app I still use or the WordPress sites I host. | Service health, dependency and security updates, and drift between main and what is deployed. |
| active | Being worked on now. Today these are pickleclaw, brineworks, and picklehome. | Every workflow. |
| maintained | Public and used by other people, or by me from more than one machine, like bktide, cq and pickled-claude-plugins. | Outside issues and pull requests, my own lag behind the repository (own-upstream), plus whatever its deployed or active tier adds. |
| handed off | Someone else maintains it, like homesick, where another maintainer merged updates in July 2026. | Only the archive question below, if that person stops too. Its README names who maintains it now. |
| retired | Public and inactive, like jeweler, whose last human commit was in 2019. | Only the archive question below. |

A repository can be in more than one tier. bktide is maintained and active while I work on it.

## Host state

A workflow that checks a host reads a host-state report. The report is the results of the host's checks, collected as JSON.

A check is a small executable that tests one thing and follows the Nagios plugin convention. It exits 0 for OK, 1 for warning, 2 for critical, and 3 for unknown, and it prints one line of status with optional metrics after a `|`, as in `DISK OK - / at 61% | used=61%;80;90`. Nagios, Icinga, Sensu, Checkmk, and Zabbix run checks in this shape unchanged, and so can cron or a systemd timer, so a check written here works with other monitoring tools. A check can be written in any language and tested on its own.

Checks cover container images, CA package versions, operating system releases past end of life, site checksums, systemd units that should be running, and the HTTP status of the sites a host serves.

One more check shape matters as much as any of those: a **dead-man's switch**, which reports the age of the last successful run of a scheduled job and goes critical past a maximum age. Five failures in 2026 were invisible because nothing had it: a backup cron that failed 101 consecutive runs over 13 days and recorded that only in a field nobody reads, a launchd sweep that silently dropped runs, a poller whose failed sweeps wrote no row so "ran and found nothing" looked like "never ran", two systemd units down for days, and almanac's own daemon, which logs nothing on a scan that finds nothing. The check lives on the host with the job, like every other check, and the Mac counts as a host for almanac's own puller and daemon.

Who owns the list of jobs was decided on 2026-11-10: both. Each host checks its own jobs from the records it already has, so picklelab's check reads systemd's last start time and result for each timer and no job changes. Almanac's own list names only its puller and daemon, which it already knows about. A new job is registered on the host that runs it, and never in almanac unless almanac runs it. The puller already writes its last completed pass to `.last-pull` in the transcripts directory, which its compose healthcheck reads, so its check needs no new marker.

A workflow never knows how the report arrived. Two transports deliver it:

- **Pull.** Almanac connects with a fenced SSH key whose forced command prints the report and does nothing else. This is the pattern the prod design uses for picklelab. It suits hosts on the tailnet.
- **Push.** The host writes the report on a schedule to a place almanac reads. It suits hosts almanac can't or shouldn't reach, because the host needs no inbound key. A host whose report stops arriving is itself a finding.

A report is one JSON file per host, named `<host>.json` in the directory `HOST_STATE_REPORTS` names. It has these fields, and no others:

| Field | What it holds |
|---|---|
| `host` | The host's name. It must match the file name and a host in `hosts.toml`. |
| `generated_at` | When the collector wrote the report, RFC 3339 in UTC. |
| `interval_seconds` | How often the collector runs. The Mac's is 300. |
| `checks[]` | One entry per check: `name` (`[a-z0-9-]+`, unique in the report), `status` (0 OK, 1 warning, 2 critical, 3 unknown), `since`, and `output`. `output` is one line of at most 500 bytes. |

`since` is when the check entered its current status, so it does not move while the status holds. The workflow files a critical or unknown check once its outage is 10 minutes old, and a warning once it is 24 hours old. An outage starts at the check's `since` and carries on while each scan that sees the check failing at the same severity comes within an hour of the last one. Critical and unknown count as one severity, and warning is its own. So a check that flaps, or moves between critical and unknown on every run, still reaches its threshold. A report whose `generated_at` is older than 30 minutes is stale, and files one task for the host in place of its checks. A time ahead of the scan's clock counts as age zero.

Each host declares its transport. picklelab is the first pull host: the puller fetches its report over a fenced SSH key, in the same pass as the transcripts, and writes it to the directory beside `mac.json`. The WordPress droplet uses pull too, once it joins the tailnet, which also lets it close SSH to the internet.

## Rules every workflow follows

- A workflow files to the backlog. bugsink-issues is the one exception today, and still files GitHub issues on private repositories until its skift destination is switched on. Issue bodies can carry transcript text or task text, so nothing files to a public repository. "Where output goes" in [vision.md](vision.md) has the full rule.
- A workflow never starts an agent. Work that needs judgment or repair is a node in the backlog that says what it needs, and the [worker](#workers) takes it. A workflow that needs a worker's answer, such as a proof that a task is done, watches the node for the result and checks it in code.
- Maintenance on an inactive repository asks first whether to archive it. A repository is inactive when no person has committed to it in 12 months. Commits from bots such as Dependabot don't count. When a workflow finds maintenance there, like an alert or an outside pull request, it files one task that asks whether to archive the repository, and it holds the maintenance until I answer. The task includes a README notice to add before archiving, which points people to a recommended path: a successor project, a maintained fork, or the tool to use instead. The workflow checks that an existing pointer still leads somewhere alive. jeweler's README points to Juwelier, which hasn't been pushed to since 2021. If I archive it, the maintenance goes away with it. If I keep it, I give it a tier, and the held findings file. A repository someone else still commits to is active by this rule, even when I don't commit to it.
- Work repositories are out of scope. I can't reach them from here. My own public repositories that I use at work are in scope: the work machine's pushes land on the same origin this Mac fetches, so origin is where the two machines meet.
- A workflow calls no model. Workers follow the budget rule.
- Every workflow has a dry run that needs no database and no token.

## Workers

A worker is whatever claims nodes from the backlog and does the work. It is a slot, not one program: anything that keeps the contract below can fill it, and more than one can run at once. A worker is not an almanac workflow. Almanac never starts one and never calls one. It takes what almanac files, and it reaches almanac only through the backlog ([ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md)).

In these docs a worker never means almanac's `Worker` agent profile, which is a capability level for an agent almanac runs inside a workflow.

[mill-tick](mill-tick.md) is what would hand a security finding, or an ordinary node labelled `mill-ready`, to mill. It only runs when started by hand, and only `sb` is opted in. That page says what a first run needs and what it doesn't protect against. [ADR 0004](adrs/0004-run-stock-mill-behind-a-tick.md) says why it's built that way.

### The worker contract

Almanac relies on every worker doing these things, whatever runs it.

- **Claims only what it may.** Ready nodes in fair-game projects, never one labelled `mine`. A repository is fair game for a worker or it isn't. brineworks and pickleclaw are fair game for farmhand today, and its scripts name them. For mill it is declared next to the tier ([tiers.md](tiers.md#what-a-worker-may-take)), and only `sb` declares it, for ordinary nodes. Others join once workers have earned it there.
- **Holds a claim while it works.** On skift that is a lease that covers the whole run, renewed if the work can outlast it, so two workers never hold the same node. At most one worker per repository, so two never edit the same files.
- **Asks the budget rule before each claim.** `scripts/budget-check` reads `budget.toml` and the transcript ages and says whether a run may start ([vision.md](vision.md) "The budget rule"). A worker that can't call it doesn't run unattended.
- **Gets clean values by default.** A node almanac files for a worker should carry numbers, choices from a fixed list, and identifiers almanac parsed against a strict format, such as a package name, a version or an advisory ID. A value that fails its check is left out, and the node says so. Clean means well-formed, not true or harmless: a package name can still be a sentence with hyphens in it. Almanac quotes raw text only when the text is the evidence, and then the next clause applies.
- **Enforces, not just promises, when the input is hostile.** Raw text is anything an attacker could have written, like a transcript line, a CI log, or someone else's issue body. Almanac quotes it as a fenced block in the node and labels the node `untrusted-input`. Almanac tracks that text by type up to the tracker. Past it, the worker has to hold the same line almanac's own `Fixer` agents do (upstream's principle 5 and [ADR 1](https://github.com/steading-ai/almanac/blob/main/docs/adrs/0001-agent-sandbox.md)), by enforcement, not by a sentence in a prompt:
  - the agent that reads the node runs its tools with no network and no credentials, and the token for its model stays outside that sandbox
  - what it produces, a patch or a comment, is checked by rules in code before anything pushes or posts it, and the credential that pushes or posts is held outside the agent
  - what it produces is as untrusted as what it read, so its answer can stop something and never approve it (upstream's principles 3 and 4)
  - its model answers are recorded, so a run can be explained afterwards

  A worker that can't do all four doesn't claim an `untrusted-input` node. Work like that stays an almanac workflow step, where the compiler enforces it, until a worker can. A node whose text I or a worker wrote carries no label, and any worker may take it.
- **Assumes it can still be tricked.** A worker that starts from a clean node still meets packages, build logs and changelogs that strangers wrote. So the model runs where it can't read the worker's own credentials, and the token the worker pushes with is short-lived and reaches one repository.
- **Never closes a finding on its own word.** It writes its result onto the node. A finding almanac filed is closed by almanac, on evidence code has checked, or by me. A proof for task-reconciler is a list of read-only checks code can run, written onto the node.
- **Writes its state before it lets go.** When it stops, it writes what it found and what is left onto the node, then releases the claim, so any worker can resume it. A stop that needs me names its reason from a fixed set: deploy, host, sign-in, decision, or stale. session-friction counts those reasons each week, and a common one becomes a node to give workers a safe way through that step.
- **Stops when it should.** When the budget rule says stop, when a burst starts in the same repository, or when a step needs me.
- **Runs local CI first.** When a repository has a local CI command, such as brineworks' `mise run ci`, the worker runs it before it pushes, so a pull request reaches the forge's CI only after local CI has passed.
- **Never merges.** The repository's rules merge. It pushes with a GitHub App token narrowed to the one repository it works ([the design](design/2026-12-07-almanac-github-app-design.md)), so the App's name on a pull request says a worker wrote it.

Parked handoffs are work like any other. When parked-handoffs sorts one as resumable, it files a node that points at it. The node is ready when its repository is fair game, its next steps are code a worker can do, and it has no `**Worker:** no` line. A worker runs the same validation as the `unpark` skill before it changes anything. A worker sees only the forge, so a handoff is ready only when its branch is pushed and nothing it needs is uncommitted or at an absolute Mac path. The `park` skill should push the branch, commit work in progress to it, and write repository-relative paths.

### farmhand

- **Status:** shipped on GitHub issues and taskwarrior tasks. Claiming from skift is built and not switched on.
- **What it is:** the manual Claude process, run on a timer. A systemd timer per fair-game repository on the almanac-runner VM, brineworks at minute 17 of even hours and pickleclaw at minute 17 of odd hours. Each tick pulls `main`, asks `scripts/budget-check`, and starts `claude -p /farmhand <repo>` with a GitHub App token narrowed to that repository. The [runbook](runbooks/almanac-runner.md) has the details. The same skill runs interactively when I call `/farmhand` myself.
- **Does:** takes one report to a state I can review in a minute, following [the farmhand skill](../.claude/skills/farmhand/SKILL.md). It gathers evidence and recommends a disposition, and it never closes a report. I decide, and I or a session I'm directing closes it. `scripts/farmhand-harvest` turns its case records into files in the repository the report is about.
- **Today's queue:** open GitHub issues labelled `almanac` and taskwarrior tasks with an `almanac_key`. Neither can be claimed, so it keeps its own claim state: a commented report counts as worked, a `<n>: hold until <task uuid>` line holds one, `.awaiting-<repo>` lists the worked reports still open, and `checks/almanac-awaiting` files a task when one waits a day.
- **On skift:** `FARMHAND_SOURCE` is `github` (the default) or `skift`. With the default, nothing reads skift. With `skift`, a tick for a repository takes one node from the skift project of the same name, and never falls back to GitHub when skift doesn't answer. An issue URL or a task uuid still works as before. The [runbook](runbooks/almanac-runner.md#moving-farmhand-to-skift) has the switch, which waits on the VM reaching skift (brined-almanac#108).
  - **What it takes.** The most urgent, then oldest, ready node that almanac filed and that has no result yet. `skift claim` takes filters and can't be told which node, and it has no filter for "not labelled `mine`" or "not worked". So the wrapper reads the list, decides in code, and claims by the node's `almanac-key:<hash>` label, which only that node should have. If another ready node has it too, the wrapper passes over both and works the rest. It checks what came back and releases anything else. The `almanac` label alone isn't enough, because the taskwarrior import put it on plain follow-up tasks.
  - **The lease.** One hour, the most skift gives, and never renewed. The systemd unit stops a run at 55 minutes, so a scheduled run ends first. It is released on every way out: a result, a failed run, a refused comment, a signal, or a claim whose answer got lost. Each skift call gets 60 seconds to answer. A run started by hand can outlive its lease. Then skift refuses the comment, nothing is posted, and the file stays in `.scratch/`. After a `kill -9` of the wrapper the node stays held until the lease runs out, up to an hour. A lease covers one node, so a tick also waits while any `almanac` node in the project is claimed.
  - **The result.** The run reads the node from a file and writes its comment to a file. `scripts/farmhand-skift.sh` checks the comment and posts it under the lease. Claim, comment and release are the only writes it has. It never completes or drops a node.
  - **What counts as worked.** A node with an unresolved comment that holds an `almanac-case` block. Releasing puts a node back in the ready set, so this is what stops the next tick from taking it again. Resolve that comment to have the node worked again. A plain comment changes nothing.
  - **After a crash.** A run that started and ended without a posted result leaves a comment that starts with `# almanac-crash` and gives the reason and the log. It counts like a result: later ticks pass over the node and work the next one, and `.awaiting-<repo>` lists it. Resolve the comment to give the node another try. At three crashed nodes in a project, or one when nothing unworked is left, every tick fails before it starts a run, because a cause outside the reports would otherwise park the whole queue and then read as a clean, empty one. It is a comment because skift keeps a lease's release reason only in its event stream, which a tick can't read back. A run that outlived its lease, or was killed with `kill -9`, can't leave one, so a later tick takes that node again.
  - **Still on the old plumbing.** `.awaiting-<repo>` is written from the nodes, and `checks/almanac-awaiting` reads it unchanged, because nothing else tells me a result is waiting. The plan is for a worked report to be a node waiting on me and a hold to be a block on the task it waits for. Then the hold lines, the markers and the check go away. That means farmhand changes the node and not only comments on it, so it is a decision of its own.
- **How many:** one in total to start. When the budget rule's about-to-expire exception applies, up to three, each in a different repository.
- **Known gap:** it breaks the untrusted-input clause today. Every report it works quotes transcript text from Bugsink, which can carry web content Brent fetched, and it reads that in a `claude -p` session that has the network and a GitHub token. Its guards are a prompt rule and an allowlist of commands, which narrow what it can do but don't take the network or the token away. It still works these reports because it only comments and never pushes code unattended; whether that is enough is an [open question](open-questions.md). On skift it is the same text and the same gap: these nodes carry the `untrusted-input` label, farmhand takes them anyway, comment-only, and the log says so each time. The gap has to close before it pushes code from one: either a reading step with no network and no credentials that hands the rest of the run only what it found, or that report's repair stays in almanac.

### mill

- **Status:** a workflow exists, mill isn't running here. mill is Steading's runner for skift nodes. Nothing claims nodes with it on a timer or unattended. The workflow below has had one supervised run with a real model, on a local copy of one npm repository with 65 alerts. In about 14 minutes it fixed 64, left one with its reason and wrote the pull request's text. A clean clone of the result built and passed its tests, and `open-pr` passed on that text with a stub for mill's verbs. The push, the gate and the merge have never run for real, only against a scripted session and a fake forge.
- **What it is:** [mill](https://github.com/steading-ai/mill) claims a ready skift node with a lease, picks a workflow for it, runs the workflow's steps (skills, checks, and gates a person answers), records each run in a ledger, and completes the node with its result. It has two layers: mill itself is the runtime, and its workflows are the work.
- **The workflow:** `mill/workflows/dependency-alerts/` takes the node [security-alerts](#security-alerts) files. It is mill's `quick-fix` at commit a9e2626, with its two working steps replaced and an audit added. `read-alerts` groups the alerts by package and finds every installed copy. `fix-alerts` moves them in one batch with the repository's own package manager until no copy is below the fix, or says why an alert is left. The instructions and the definition of done are in the skills, because the node carries data and no instructions.
- **Running it:** pass `--workflow-dir` with the workflow's own directory. mill finds the check scripts only there, and the run stops at `clean-tree` without it. If nothing can be fixed there is no commit, so the run stops at the commit step and files a gate that asks a person. That is the intended ending. The run can't go on from there, so file what still needs doing, close the finding, and then close that gate. To try again later instead, run `mill restart` on the finding and then complete the gate.
- **What code checks and what the model says:**
  - **Code:** a commit exists, the tree is clean, and what `npm audit` finds in each npm lockfile before and after the change. A change that adds an advisory or another vulnerable copy goes back to `fix-alerts` once. If the next try adds one too, the run stops and asks a person. That can fail a change that is better overall, because the version that fixes an alert can have newer advisories of its own. What is still vulnerable is only reported, because some alerts have no fix yet.
  - **Whether npm installs what the lockfile says:** `npm audit` reads the versions a lockfile names, and npm can install others. So before the audit, the check runs `npm ci --ignore-scripts` on the change's lockfile in an empty scratch copy under `.git`, with every platform's packages, and compares what is on disk with the lockfile. If npm refuses the lockfile, installs another name or version, leaves out a package the lockfile lists, or installs one it doesn't list, such as a copy bundled inside another package, the change goes back to `fix-alerts` like an added advisory, and nothing in that lockfile is called cleared. npm itself doesn't list the copies bundled in a package for another platform, so those are added to the audit instead. If npm can't finish, an unreachable registry included, or it fails on a lockfile and manifests the change didn't touch, the lockfile is `NOT CHECKED`.
  - **What npm may do there:** a tricked session may have written the lockfile and manifests. npm runs only when every dependency in them is a registry version, range, tag or alias, and every download is from a registry the base's `.npmrc` names or from npmjs. Anything else, a git, URL or path dependency included, is `NOT CHECKED`. So is a lockfile whose `.npmrc` the change alters, because a real install reads the new one. These limits hold for `npm ci` and `npm audit` alike: npm runs no scripts and no git. It gets the base's registry settings and none of the user's, and only the path, home, temporary folder, proxy and certificate variables, plus those the base's `.npmrc` names. It never gets a variable named for GitHub, Anthropic or Claude, so a lockfile whose registry needs a GitHub token is `NOT CHECKED`.
  - **What it doesn't prove:** the check proves that npm installs what the lockfile names, on every platform. Whether those versions are vulnerable is still `npm audit`'s answer for the lockfile, so an advisory its database lacks is missed. An alert on a package that is now in the repository itself, as a workspace for example, is `NOT CHECKED`, because npm 11 doesn't audit those. Only lockfiles of version 2 or later are installed.
  - **When npm would say clean without looking:** offline, or with a registry that answers nothing, npm reports no vulnerabilities and no error. So each audit also carries three packages known to be vulnerable, and a lockfile counts as checked only if npm reports one of them. If all three advisories are ever withdrawn, every audit says `NOT CHECKED` until the list in `audit-lockfiles.cjs` changes. So does one of a lockfile that already has all three. The audit uses only the registry settings and `legacy-peer-deps` from the base commit's `.npmrc`.
  - **The base commit** comes from `origin/HEAD`, which the session could move. The report names it and the gate asks a person to check it. If it is the change itself, the report says `NOT CHECKED`.
  - **When the audit can't run:** a lockfile it knows from another ecosystem, an unreachable registry or a missing npm makes the report open with `NOT CHECKED` or `NOT FULLY CHECKED`, and the step records exit 3, not 0. Every full report also says that only npm lockfiles were read, because other manifests and GitHub Actions aren't all named.
  - **The pull request's text:** after a skill step that closes on a URL and left no pull request, mill opens one itself with the node's title and body, and the node can list a secret alert. So no step here closes a session on a URL. A session writes the text to a file, and the `pr` check validates it, pushes and opens. It refuses text and commit messages that have words such as "secret" or "revoke", or that talk of a key or token that leaked or has to be rotated. It also refuses to push a commit other than the one the audit named. The guard on the text is a list of words, so a person still reads the text at the gate, after it is public.
  - **The model:** which alerts the node lists, which were cleared, why the rest were left, and that the build and tests passed. mill gives a check nothing from the node, so no check compares the alert list with the lockfile.
  - **The person** sees both. The gate quotes the audit's own text, and the pull request has the model's account.
- **Ordinary nodes:** `mill/workflows/gated-quick-fix/` is mill's `quick-fix` at 0.3.0 with two changes: a `test` step before the pull request, and a gate at the end that waits for a person. It has never run in `mill-runner`. One run in the `mill-trial` sandbox, without the pull request and the gate, broke a test in `sb`, went back to `implement` with the output, and passed. [mill-tick.md](mill-tick.md#ordinary-nodes) says which nodes get it.
- **A person merges.** The last step of both workflows is a gate with no `auto` policy, and it never asks the forge to merge. `scripts/check-mill-gates` fails `hk check` and `mise run test:portable` if an `auto` key appears in any workflow under `mill/workflows`, or if one doesn't end in such a gate.
- **Fitting the slot:** the farmhand skill would be a skill step, its "cannot tell" and "needs a decision" endings gates, and its case record the run's result. mill's claim loop, run states and ledger would do what the timers, the claim state and `scripts/farmhand-harvest` do for farmhand.
- **What it lacks against the contract:**
  - **Never closes a finding on its own word.** Completing the gate completes the finding, and mill doesn't ask the forge whether the pull request merged. Turning the gate down leaves the finding open and blocked. Under `mill work` the result it writes then says only that every step completed, so the alerts that were left are in the node's artifacts and the pull request. security-alerts files again only when the set of overdue alerts changes, so a finding closed early can stay lost. Dropping the gate under `mill work` leaves the run waiting forever. Closing the finding while the run waits makes a mill worker close the pull request and delete its branch at its next sweep, and leaves the gate open. `mill restart` has the worker do the same at once and keeps the finding open, but the old gate still blocks it, so no new run starts until that gate is completed. The mill-runner VM has no worker, so there a person closes the pull request and deletes the branch. The gate's text says all of this, and text is all that guards it.
  - **The untrusted-input clause.** Every skill step resumes one session and gets the node in its prompt, so the steps with a shell have read it. Each step has a `tools.deny` list, which takes tools away: `read-alerts` and `audit-report` have no shell, no writing, no web and no subagents, and `pr-text` can only read and write files. `tools.allow` only answers permission prompts. The lists name the tools that exist today, and an MCP server the host mounts on every step needs its own entry. mill is not eligible for an `untrusted-input` node by the contract, and security-alerts nodes carry that label.
  - **Assuming it can be tricked.** On mill's `local` workspace the model runs as the same account as mill, so a tricked session can reach mill's forge token.
  - **The sandbox.** mill runs steps on its `local` workspace by default. A session there runs as the worker's own account with its HOME, so its shell reaches whatever that account can, credentials and network included. mill's docs call `local` a test backend, not one for production work. mill also ships `--workspace machine`, which runs the steps in a container without that HOME. The container still reaches the network, through a proxy with no list of allowed hosts. The `toolchain` step runs only there. On `local` it is skipped, and the session isn't told.
  - **The budget rule.** It backs off when the model provider refuses a request, and its roadmap plans per-run and per-day cost caps, but nothing holds it off while I'm in a burst.
  - **Where it runs.** Today it runs on Steading's `core` host, with host roles that homestead provides, not on a host here ([open-questions.md](open-questions.md)).
  - **Which nodes.** `mill run --workflow dependency-alerts` names the workflow for one node. Without that, mill uses the project's default, or its own assessment, which chooses among every workflow it has loaded for the project or the organization. This one is scoped to the organization, so once it is loaded the assessment can pick it for any node, and a project that has it as default sends every node down it.

## Catalog

### bugsink-issues

- **Status:** shipped.
- **Watches:** OpenClaw transcripts pulled from picklelab, which it ships to Bugsink as one event per failed tool call, and then Bugsink's open issues for that project.
- **Reports:** one issue per Bugsink issue that is unresolved, not muted, and has as many events as its error class needs. Bugsink groups by service, tool, and error class. An issue that regresses after being resolved files again. Brineworks failures go to brineworks, and everything else goes to pickleclaw.
- **Moving to skift.** Decided 2026-12-08: once the router sends to skift, bugsink-issues files a skift node instead of a GitHub issue, and resolve-on-close resolves or mutes the Bugsink issue when its node completes instead of when an issue closes. farmhand is the only reader of these issues, and two queues is the plumbing [ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md) exists to remove. What GitHub gave up: an issue next to the code that a pull request closes with `Fixes #n`, and that someone else could see. Nobody else reads them. Revisit if someone other than me or a worker starts working these.
  - **Built, not switched on.** `BUGSINK_ISSUES_DESTINATION` is `github` (the default) or `skift`. With `skift`, a report files a node in the skift project of the repository's name (`brineworks` or `pickleclaw`), and a node whose body quotes transcript text carries the `untrusted-input` label, as every skift filing does. `skift` without `SKIFT_ADDRESS` stops the daemon at startup, so a lost address never falls back to GitHub. With the default, nothing reads skift and nothing else changes: the farmhand worker still reads `gh issue list`.
  - **How resolve-on-close reads both.** With `skift`, it reads the almanac issues on GitHub (when `GITHUB_TOKEN` is set) and the `almanac` nodes in both projects, as one list of linked items. Rule unchanged: the newest linked item wins and its generation has to match. A done node is a completed close and resolves. A dropped node is a not-planned close and mutes. So closing an old GitHub issue after the switch cannot resolve a Bugsink issue that has a newer open node, and completing the node first resolves it whatever state the old issue is in.
  - **A failed read acts on nothing.** If listing GitHub or skift fails, resolve-on-close settles nothing that scan, and filing carries on. A partial read could leave out the newer item and act on an older close.
  - **What skift gives.** A node has `status` (`open`, `done`, `dropped`), `labels`, `body` and `created_at`, and no completion time. A closed node's time is its creation time, so a drop mutes only when the Bugsink issue was not woken after the node was filed. That errs toward leaving an issue alone. A body that does not parse leaves it alone too. Everything parsed from a body is untrusted: only the lines before the first blank line count, as for GitHub issues.
  - **What the switch still needs, in order:**
    1. Deploy this build with the default. Nothing changes.
    2. Get farmhand ready to read nodes, since reports move with the flip. The code is in (skift node brined-almanac#74), off by default. What's left is the VM's access to skift and the setting, in the [runbook](runbooks/almanac-runner.md#moving-farmhand-to-skift), which also places the next step.
    3. Set `BUGSINK_ISSUES_DESTINATION=skift` in prod.env and redeploy. One setting switches both halves. The runtime admits each delivery id once per store, and the store already holds every open report's GitHub id, so skift deliveries have ids of their own (`bugsink:<issue>:skift~<generation>`). The first scan then files a node for every Bugsink issue still unaddressed, beside its open GitHub issue, and reads both from then on. GitHub's ids are unchanged, so a deploy with the default admits nothing again.
    4. Close an old GitHub issue only after confirming its node exists: list the project's nodes (`skift node list -p brineworks --label almanac`) and find the one whose body links the same Bugsink issue, then close the issue with a link to that node. An old issue closed as completed with no newer node resolves its Bugsink issue. With the node open, the node is newer and the close resolves nothing.
    5. To go back to `github`, finish or drop the open nodes first. The default reads no nodes, so an open node would look absent and an old closed issue could resolve its Bugsink issue. The store has seen the GitHub id of every report filed before the switch, so the rollback files no GitHub issue again for those. It files one for a report that first crossed its threshold, or regressed, after the switch, because only the skift id was admitted for it.
- **Model:** none.
- **Design:** [the tracker consumer plan](plans/2026-11-10-tracker-consumer.md). It replaced the per-day `tool-failures` filer of [the tool error scan design](design/2026-11-06-tool-error-scan-design.md).

### task-reconciler

- **Status:** next.
- **Watches:** pending taskwarrior tasks for active and deployed repositories.
- **Closes:** a task when code confirms one of these:
  - a merged pull request or a commit on main names the task by UUID, after "closes", "fixes", or "resolves", or with no not-done phrase in the same sentence. The starting not-done phrases are "still open", "tracked in", "phase N", "follow-up", "part of", and "refs". A UUID next to one of them only marks the task as probably done. On commits from 2026-06 to 2026-11, this rule closes 32 of the 35 tasks commits cited and marks the other 3, which are all still open.
  - the task cites a pull request that has merged, or an issue that has closed
  - a worker's proof checks out (see below)

  Each close goes through the `Resolve` effect ([steading-ai/almanac#33](https://github.com/steading-ai/almanac/pull/33)), which completes the node with the evidence as its result. One node per day lists what closed, so I see every close and can reopen a mistake.
- **Reports:** tasks that are probably done on weaker evidence, such as a merged pull request that touched the files the task cites, or a cited line that no longer looks the way the task describes. The report is one node per project per day. A UUID next to a not-done phrase lands here too, since no model reads the sentence.
- **Evidence hunt:** for a task code can't decide, the reconciler files a node asking for a proof, and a worker takes it. The worker reads the task and the repository and writes a proof onto the node: a list of read-only checks code can run, such as a commit that must be on main, a file on main that must contain or lack a pattern, an issue or pull request that must be closed, and CI that must have passed on main at or after a given commit. A test that exists and passed in CI stands in for running it, so a proof never runs repository code. The reconciler sees the node change, runs every check, and resolves the task only if all of them pass. If the worker finds the work isn't done, it writes what's left onto the task, which is useful on its own. The proof is worker output, so it is untrusted until code has checked it.
- **Reads:** skift directly, once the import runs. Its ready set and blocks already say what is open, so the reconciler reads nodes and their links instead of a taskwarrior export.
- **Model:** none. The evidence hunt is work for a worker under the budget rule, and suits the end of a window that would otherwise expire.
- **Why first:** it shrinks the backlog that the task-resurfacer has to choose from, and its first version needs no model. parked-handoffs checks the same kinds of evidence, so the two share that code.

### security-alerts

- **Status:** shipped 2026-11-09.
- **Watches:** Dependabot and secret scanning alerts on deployed, active, and maintained repositories, through the GitHub API, with a read-only token. Code scanning is out of scope: nothing runs it on a watched repository.
- **Reports:** a task on `task:<repository name>` for each repository with an overdue alert, listing every overdue alert by severity. An alert is overdue when it is still open after its window: secret 0 days, critical 2, high 14, medium 30, unknown 30, low 90. Renovate and Dependabot get that long to fix it, and an alert fixed inside its window never files. The delivery ID carries a digest of the overdue set. Without skift, a rescan files nothing new, and a change to the set files a fresh task. With skift, "One open node" below applies. A second task on `task:brined-almanac` lists the coverage gaps: scanned repositories with Dependabot alerts off, and public ones with secret scanning off. Nothing here files an issue. See the [design](design/2026-11-08-tiers-and-security-alerts-design.md).
- **Model:** none.
- **One open node:** when tasks go to skift, the scan first asks it for the project's open `almanac` nodes. A repository with an open overdue node files nothing. The node is matched by its title and never its body, so nodes imported from taskwarrior count. The coverage task follows the same rules with its own node.
  - **After a close:** the next scan files the set as it then stands. The exception is a set that was already filed earlier the same UTC day, which waits for the first scan of the next day. Alerts left open on purpose therefore come back at most once a day for each set. To stop them, dismiss the alerts on GitHub.
  - **Why once a day:** the store remembers every delivery ID forever and drops a repeat silently, so the ID also carries the UTC day. The day also recovers a finding that almanac gave up delivering. Counting closed nodes instead would file again on the next scan, but it would read a list that only grows, it would file every 15 minutes against a worker that closes nodes without fixing anything, and one lost delivery would silence the set for good.
  - **Existing duplicates:** the scan closes nothing, so a repository that already has several open nodes keeps them until someone closes them.
  - **Archived project:** skift takes no node there, so that repository files nothing, and each scan logs why. Other repositories and the coverage task go ahead. If the repository should not be watched, remove it from the tiers.
  - **Unreadable skift:** that repository is skipped and the coverage task is held, as after a failed GitHub read, and the scan logs it.
  - **Known limit, a worse alert:** an open node hides every later alert. Its title, body and priority stay as filed, so a new critical alert or a leaked secret shows up nowhere in skift until the node closes. Nothing tells a worker to read the live alerts. The pinned tracker can't update a node, and a second node would break the rule.
  - **Known limit, a slow write:** a finding is filed after the scan that found it. If skift has not taken the node by the next scan, and the set has changed or the UTC day has turned, the repository gets two nodes.
- **Known gap, clean values:** the node lists its alerts as quoted text, with the `untrusted-input` label, though package, version and advisory ID all have strict formats. Parsing them is the fix on this side. The label would stay, because upstream's skift tracker treats the whole body of a filed node as raw text, so that needs a change there too.
- **Inactive repositories:** the archive question is not built yet. No watched repository is inactive today.
- **Later:** upstream's [roadmap](https://github.com/steading-ai/almanac/blob/main/docs/roadmap.md) M2, "Exposure", joins a CVE feed against an inventory of what each repository, image, and host contains. When it lands, use it for the images and hosts on picklelab and the WordPress droplet instead of writing that here. A Dependabot alert covers a lockfile. It says nothing about a host's base images, its CA package, or a release past end of life, which is what the eMudhra advisory turned on.

### continue-work

- **Status:** folded into the [worker](#workers) on 2026-12-08 ([ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md)). It was to be the workflow in which almanac started workers in a sandbox, took back their patches, and pushed them. Almanac's part is now to file the work: findings, resumable handoffs from parked-handoffs, and follow-ups on workers' own pull requests, such as review comments and failing checks, each as a node. Fair game, handoffs and stops are all in the [worker contract](#the-worker-contract).

### task-resurfacer

- **Status:** next, after task-reconciler.
- **Watches:** pending tasks and resumable parked handoffs, ranked per repository by age, priority, and recent activity. On skift, the ready set already drops blocked nodes and orders by priority, so the resurfacer adds the per-repository cut, recent activity, and the handoffs.
- **Reports:** a short list of open tasks and handoffs for each repository, which a Claude Code SessionStart hook shows when a session starts there. Almanac computes the list. The hook only reads it, because almanac is not a chat surface.
- **Weekly, burst orphans:** tasks created during the last burst that nothing has touched since, per project. Half of all completions happen within a day of creation, and the rest is a long tail: in the week of 2026-10-26 a burst created 166 tasks and completed 74. Neither the reconciler nor the ranked list says which burst a task came from, and this list is what to review before parking a project.
- **Model:** none.

### parked-handoffs

- **Status:** next.
- **Watches:** three places a handoff can live. Since 2026-11-08 `park` writes to the vault's parked-sessions folder when second-brain is configured, so that folder comes first. The legacy `.parkinglot/*.md` files in every checkout under `~/github.com` come second: 242 of them on 2026-11-08, 167 older than 30 days and 5 touched in the last week. Third, Claude Code memory files of `type: project` whose body describes unfinished work. 141 of 243 memory files were project type on 2026-11-08 and many are parked-work snapshots; a handoff there is a handoff in the wrong place, and the report says so.
- **Reports:** each handoff older than a week, sorted into one of three groups by evidence in code:
  - **captured.** Its branch merged, its pull request closed, or a task names it by path or by topic. It can go.
  - **resumable.** Its branch or worktree still exists and nothing else tracks the work.
  - **orphaned.** Nothing else tracks the work and its branch is gone. Only the handoff remembers it.

  Orphaned handoffs matter most. Deciding what to do with one is my call, so the workflow files one task per repository per day.
- **Model:** none.
- **Needs:** read access to the checkouts, the vault, and `~/.claude/projects/*/memory/`. The compose stack in [the prod design](design/2026-11-06-prod-on-the-mac-design.md) mounts `~/github.com` and the vault read-only. Add the mounts to that design when this workflow is built.

### left-behind

- **Status:** next, in M2 with parked-handoffs.
- **Watches:** the working state of every checkout under `~/github.com`: commits ahead of the remote, local branches with no remote, dirty working trees, stashes, and worktrees by last commit date.
- **Why:** nothing watches checkout state, and a burst leaves a lot of it. On 2026-11-08 five repositories had real unpushed commits (41 in one), 26 had dirty trees, 107 local branches were unmerged into their default with 51 of them on no remote, and 145 worktrees existed, 22 of them last committed in July to September. The vision's one session that stopped with work committed but not pushed is the small version of this.
- **Reports:** everything at first, one task per repository per week, with the thresholds in code next to the workflow. Decided 2026-11-08: start loud, quiet it down quickly, and keep recording the counts under each threshold so the thresholds can be retuned from data instead of guessed. A dirty tree in a repository with a session active today is noise, so the first threshold to add is "idle for N days".
- **Model:** none.
- **Feeds:** workers, which need to know whether a handoff's branch is pushed before a worker can take it, and parked-handoffs, whose "resumable" group depends on whether a branch or worktree still exists.
- **Needs:** the same read-only mount of `~/github.com` as parked-handoffs.

### own-upstream

- **Status:** next, in M2 with left-behind, which it shares code with. left-behind looks at what this machine has that origin lacks. own-upstream looks the other way: what origin has that this machine, and the copies installed on it, lack.
- **Why:** the tools I build, I also use, at home, at work and on the dev VM, and other people contribute to some of them. A fix made on one machine is invisible on the others until something pulls, so the same problem gets fixed twice, and an installed copy keeps a bug its source fixed months ago. On 2026-11-08 the cq checkout's main was 69 commits and ten weeks behind origin/main, which had moved from another machine and from an outside contributor, while the cq binary on the same Mac was built from a commit newer than the checkout. pickled-claude-plugins had twelve origin branches carrying work no local branch had, two of them 23 commits each. dotfiles' main was in sync, but seven origin branches carried unmerged work and four of them had no local branch, one 61 commits deep. Installed plugin versions were ahead of the marketplace manifest for one plugin and behind it for two.

  The cq case had a price the same day. The installed binary was v0.7.0, built from a commit of 2026-09-11; origin's main was at v0.11.0 and included a 2026-10-16 fix that caps DuckDB threads and memory per cq process. Two cq processes without that cap, retrying on a conflicting lock, hung the Mac during the review that found this. The fix had been on the public repository for three weeks.

  The root cause was two installs of the same tool. mise had cq 0.11.0, but a `cargo install` from September had left 0.7.0 in `~/.cargo/bin`, which sat ahead of the mise shims on `PATH`, so every shell ran the old one. A parallel session that afternoon found it, moved cq to mise's copy, and reindexed: the index shrank from 7.8 GB to 1.25 GB and `cq projects` went from over seven minutes to two seconds. The PATH order and the leftover `cargo:` entry in mise are dotfiles problems and were still open that evening. Version lag was the symptom; the shadowed install was the cause, and the watcher has to see both.
- **Replaces a manual check.** Taskwarrior task `87e5a33b-c04e-4cab-a7a0-b4a1c94e04a3` (dotfiles) is the hand version of this workflow: a baseline of installed plugin versions from 2026-10-18 and a note to verify them again. It has been re-annotated once and never closed. own-upstream makes it a report, and the task closes when the report runs.
- **Watches:** for maintained-tier repositories, after a read-only fetch:
  - the checkout's default branch against origin's: commits behind, and the age of the last fetch
  - origin branches with commits not on the default branch and no local branch of the same name, with their age. This is work in progress on another machine, or a contributor's branch
  - commits and merged pull requests by other people since the checkout last moved
  - installed copies against their source: plugin versions in `~/.claude/plugins/cache` against the marketplace manifest on origin's main, and `cargo install --list` commits against origin's main, for cq and anything else installed from a git source
  - the same tool installed more than once: for each tool a maintained-tier repository ships, every copy on `PATH` (`which -a`), mise's copy, and `~/.cargo/bin`, with the version each reports. A report when `PATH` resolves to a copy that isn't the newest, which is what shadowed cq 0.11.0 with 0.7.0
- **Reports:** one task per repository per week with the lag in each direction, and a line for task-resurfacer's SessionStart list: this checkout is N commits behind origin, these origin branches have work, your installed copy is at version X and main is at Y. A burst in a repository then starts by pulling, not by rediscovering.
- **Duplication:** a local branch or dirty tree that touches the same files as an origin branch from elsewhere is the clearest sign of the same fix being made twice. The first version reports the overlap by file path and leaves the judgement to me.
- **Memory is per machine.** Claude Code memory files under `~/.claude/projects/` don't sync between machines, so a lesson recorded at work is not on this Mac. lesson-spread reads this Mac's memory only. Rules in dotfiles do sync, which is one more reason a lesson that applies everywhere should become a rule.
- **Model:** none.
- **Needs:** fetch access to origin for maintained-tier repositories, read-only. The container can fetch public repositories without credentials; private ones in that tier wait for the GitHub App. Plus the `~/github.com` mount and read access to `~/.claude/plugins/cache` and `~/.cargo/.crates.toml`.

### github-notifications

- **Status:** next. A source, not a workflow: it files nothing itself, and oss-maintained and oss-contributions read from it.
- **Watches:** my GitHub notifications, through `GET /notifications`.
- **Why:** notifications are the signal GitHub already pushes to me. Each thread says why it reached me (`mention`, `review_requested`, `comment`, `author`, `assign`, `ci_activity`, `state_change`, `security_alert`), across every repository, including other people's projects where no webhook reaches. Polling every issue and pull request I've opened reconstructs that signal from diffs, and misses what isn't mine to list, like a mention on someone else's thread. The web inbox doesn't work as the fallback either: it mixes in a work organization I can't sign in to from here, and those threads show up as blank pages I have to click past to reach the rest. Decided 2026-11-12.
- **How it reads:**
  - Each scan sends `If-Modified-Since` with the last `Last-Modified` it saw, so a quiet inbox costs a 304, and it waits at least the `X-Poll-Interval` GitHub returns.
  - A thread's id and `updated_at` make the delivery id, so scanning the same thread twice changes nothing, and a new comment on it is a new event.
  - It never marks a thread read or changes a subscription. The inbox is still mine to read.
  - A notification only says where to look. The workflow that takes it reads the issue or pull request's current state before it reports anything, the same way upstream treats a webhook.
  - A thread from an organization outside my own accounts is dropped. The token is never authorized for the work organization's SSO, so its threads shouldn't arrive at all, and the drop is the backstop.
- **Model:** none.
- **Needs:** two credentials, split the way [Octobox](https://github.com/octobox/octobox/blob/main/docs/INSTALLATION.md#running-octobox-as-a-github-app) splits them. Decided 2026-11-12.
  - The inbox is read with a classic personal access token that has only the `notifications` scope. The notifications endpoints accept classic tokens and OAuth app tokens, which are the same kind, and nothing else: a GitHub App or fine-grained token has no inbox to read. It gets its own variable, the way security-alerts has `GITHUB_ALERTS_TOKEN`, and nothing else uses it.
  - A thread's current state on a public repository is read with the same token, since any token reads public data. On a private repository it comes from the GitHub App, once it is installed on the maintained tier as well as the fair-game repositories. So the token never needs `repo`, the scope that would let it write to every repository I own. A thread on a private repository the App isn't installed on, like someone else's, is dropped, because nothing can read its state and the OSS workflows are about public projects.

### oss-maintained

- **Status:** next.
- **Watches:** issues and pull requests from other people on maintained-tier repositories, through almanac's native GitHub source, and github-notifications for the threads on them that ask for me.
- **Reports:** a pull request that needs my review, an issue that waits on my answer, or a thread that has gone quiet.
- **Model:** none to start.
- **Needs:** the GitHub App workers use ([the design](design/2026-12-07-almanac-github-app-design.md)), installed on maintained-tier repositories too.

### oss-contributions

- **Status:** next, after oss-maintained.
- **Watches:** issues and pull requests I opened on projects I don't own alone: shared ones like steading-ai/almanac, and other people's like openclaw and get-bb/bb.
- **Reports:**
  - a maintainer who replied or asked me a question
  - a pull request with failing checks or merge conflicts
  - an issue that was closed or fixed upstream, together with the workaround in my code that it makes deletable

  To find workarounds, a workaround names its upstream issue in a comment, and the workflow searches for that link.
- **Model:** none.
- **Needs:** github-notifications. The repositories are not mine, so webhooks are not available, and a thread's notification is the trigger instead: a reply, a review, a failing check, or a close on something I opened. A slower scan of the issues and pull requests I opened still runs, to catch an upstream close that sent no notification and threads I unsubscribed from.

### session-friction

- **Status:** next.
- **Watches:** my Claude Code transcripts under `~/.claude/projects/`, read through [cq](https://github.com/technicalpickles/pickled-claude-plugins/tree/main/plugins/cq). bugsink-issues does this for Brent's transcripts. This workflow does it for mine.
- **cq is the tool**, decided 2026-11-08, and it has gaps to close before a daemon can lean on it. On 2026-11-08 two processes ran `cq sql` at once, the second got a conflicting lock on the DuckDB index, both retried in loops, and the retries plus an index sync hung the Mac. What this workflow needs from cq, sorted as integration point, feature gap, or ops: a way to read while another process indexes, or a single long-lived reader other callers query (feature); `--no-reindex` as the default for a secondary reader, with lock waits instead of retry loops (feature); a schedule for the index sync so the daemon never triggers one (ops); and a way to tell eval-harness sessions from mine. They run from `/private/tmp/claude-501/`, so the project path already tells them apart, and they were 0.6% of assistant messages in 2026-09 to 2026-11 (integration point).
- **Attribution:** since about 2026-10-16 nearly every session starts from `~/github.com` and works in worktrees, so the transcript's project field says `github.com` for 28k of 113k messages since 2026-09-01, and for 67% of them since 2026-10-16. Decided 2026-11-08: attribute by `cwd` first, tool-call paths second, git only as a fallback. Every transcript message carries a `cwd`, and 68% of messages have one inside a repository or its worktree, so they attribute directly. For the rest, the file paths in tool calls named a repository in 34 of the last 40 sessions. The same answer serves the budget rule and the worker loop.
- **Schedule:** weekly, at the end of the week, the same window as the review I did by hand for picklelab on 2026-10-18. Running it when a burst ends waits until the weekly version shows the counts are useful.
- **Counts:** only what transcripts record exactly. That review found its regex counts overcounted when agents quoted error text, and it couldn't measure hand-backs at all. The first version counts:
  - auto-mode classifier denials and permission rule denials, grouped by reason
  - usage-limit stops
  - failed tool calls, grouped by command. Sandbox denials count only when the call itself failed, not when a result quotes the error.
  - the same command attempted three or more times in one session
  - worker stops by reason, from workers

  Hand-backs and the time friction costs stay out until something measures them.
- **Reports:** by whether a task tracks the item. An untracked item over its threshold becomes a task with its count and the sessions it came from. A tracked item gets the week's count annotated on its existing task, so the evidence stays current without a new task.
- **Model:** none for the counts, which are SQL over cq. Ranking the items and writing a summary is a node for a worker, under the budget rule. That work suits the end of a window that would otherwise expire.
- **Feeds:** lesson-spread. A friction item with a fix becomes a lesson.

### lesson-spread

- **Status:** later, after session-friction.
- **Watches:** lessons I already record, in this order:
  1. Claude Code `feedback` memories. On 2026-11-07 there were 69 of 243 memory files. Each holds one lesson with how to apply it, scoped to one project, so the open question for each is whether my other projects need it too.
  2. Devlog entries in the vault, 106 session notes in the inbox alone. They're prose, so pulling a check out of one is work for a worker under the budget rule.

  Rules in dotfiles are where a lesson ends up, not a source. They already apply everywhere.
- **Reports:** other repositories where a lesson applies and has not been applied. A repository qualifies when it uses the same tool and lacks the fix. For example, a lesson about hk's `builtins.gitleaks` scanning gitignored files applies to every repository with an `hk.pkl` that uses it.
- **How:** each lesson names a check that code can run against a repository, such as "has `hk.pkl`" plus "uses `builtins.gitleaks`". Where a lesson can't name such a check, the workflow files a node for a worker to judge whether it applies.
- **Prefer structure:** a lesson that applies to every repository files one task to promote it to a dotfiles rule or a lint. A lesson that applies to a few files one task per repository that lacks it.
- **Model:** none for lessons with a check.

### host-state-reports

- **Status:** shipped. Live for the Mac on 2026-11-10 and for picklelab on 2026-11-11.
- **Watches:** the JSON report each host's collector writes into `HOST_STATE_REPORTS`, one file per host declared in `hosts.toml`. Unset, the scan prints a skip message and finds nothing. The Mac's collector runs every 5 minutes with two checks, the age of the puller's last completed pull and the health of the prod stack's containers. picklelab's collector runs every 5 minutes too, with a check for each picklehome timer, long-running unit, and tailnet site, and the puller fetches its report.
- **Reports:** a task on the host's project for each check that has been failing long enough, and one when a host's report stops arriving or can't be read. The delivery ID is `<host>/<check>/<UTC minute of since>` or `<host>/stale/<UTC minute>`, so a rescan files nothing new. A stale minute is the old report's `generated_at`, the unreadable file's modification time, or, when the file is missing, the scan that found it missing. A finding that comes back within an hour of the last scan that saw it, due or not, keeps its outage's first `since`, so a flapping check or an unreadable report rewritten every run files one task. After a longer recovery, a new outage files a fresh task, even on the same day. A live scan saves that memory to the file `HOST_STATE_EPISODES` names, so a restart or a redeploy keeps it, and each scan first takes up a save by another live run, so a live `backfill` beside the daemon keeps it too. When a save fails, the next scan finds the file unchanged and keeps what it remembers. A host's stale outage also outlives the hour until a scan sees that host's reports current, so a gap between scans (the Mac asleep) inside one missing outage keeps its first minute. A missing, unreadable or garbled episodes file starts empty and says so on stderr: an outage open at the time may file once more, and none is dropped. A file in the directory that no declared host owns is logged and ignored. The thresholds are in the Host state section above.
- **Closes:** every task a check filed, once the check has been ok for over an hour (`RECOVERY_HOLD`) and no scan in that hour saw it broken. The delivery ID is `<host>/<check>/ok/<UTC minute of since>`, so each recovery closes once. Runs are keyed by `<host>.<check>`, the same for every outage of one check, and the close is a `Resolve` of what that key filed, with `host-state: <check> ok on <host> since <time>` as the evidence. Waiting out the hold means a break after the close starts a new outage and files a new task, rather than continuing the closed one. It needs no memory beyond the report's `since`, so a recovery after a restart still closes. A host's stale tasks close the same way once its reports have been current for over an hour, keyed `<host>.stale` with the delivery ID `<host>/stale/ok/<UTC minute of the first current scan>`. A report says nothing about when it started arriving again, so that hour is counted from the first scan that found it current, which the episodes file keeps across a restart. A pending event is replaced by a newer one for the same key, so a recovery can be lost to a new outage that arrives before it runs. The next recovery closes both outages' tasks.
- **Model:** none.
- **Preview:** `scripts/host-state-dry-run <reports-dir>` prints what a directory of reports would file, with no database and no token. It is a first scan, so a report that is merely old shows no stale finding; see the runbook's Host state section.

### service-down

- **Status:** folded into [host-state-reports](#host-state-reports) on 2026-11-11. Every check a host reports, including a unit that should be running and a site that doesn't return 200, already files through that workflow, so service-down needs no workflow of its own. On picklelab, a stopped timer filed a task 14m35s after it stopped.
- **Still to come:** the WordPress droplet as a host. One of its sites returned HTTP 500 for weeks while it was compromised, and nothing reported it. picklehome's watchdogs (disk_monitor, exec-approvals-watch, brineworks-server-watch) become checks one at a time in M6, starting with disk_monitor. Each watchdog's timer and Telegram alert retire once its check has filed through almanac.

### merged-on-red

- **Status:** later.
- **Watches:** merges to main on active repositories and their CI status at merge time, plus the CI queue itself.
- **Reports:** a pull request that merged before CI finished or with a failing check, and whether main went red after it. Also CI queue time per pull request and the runner count, decided 2026-11-08, because the queue is why people merge early: in 2026-10 the median pull request waited 26 minutes on a single runner, the longest 68, and 8 of 20 merged before CI finished.
- **Model:** none.

### deploy-drift

- **Status:** later.
- **Watches:** the difference between what is merged and what is running, starting with `openclaw-ro drift` on picklelab.
- **Reports:** a plugin enabled in config but not loaded, a stale checkout, or a container built from an old image.
- **Model:** none.

### skill-drift

- **Status:** later.
- **Watches:** skill copies that Brent edits in its workspace against their source.
- **Reports:** an edit that the next sync would overwrite.
- **Model:** none.

### credential-expiry

- **Status:** later, in M6. It was moved to M1 as a host check on 2026-11-08 and moved back on 2026-11-10.
- **Watches:** authentication errors in agent transcripts and service logs.
- **Why not a host check:** on 2026-11-08 the credential broker was unreachable for over an hour. Every `gh` call and every signed commit hung in every agent session on the Mac, and nothing reported it. A check on the Mac that runs `gh auth status` looked like the cheap answer. It isn't one. The broker approves by launcher, the app that started the command. A request an agent session starts is approved by an automatic rule. The same command under launchd has no rule and waits for a person, so the check timed out on every run when it was tried. Even with an exemption it would test a path no agent session uses, and could stay green while every session hangs. The failure shows up in the transcripts, so that is where this reads.
- **Reports:** a credential that has started failing, such as an expired OAuth refresh token, or sessions whose credential calls hang or are refused.
- **Model:** none.

### deployed-upkeep

- **Status:** later. It starts as Renovate plus upstream's `almanacs/renovate`, and becomes a small workflow of ours once mill can take the repairs.
- **Why:** on 2026-11-07 only dotfiles and dotfiles-devcontainer had Renovate, and most deployed-tier repositories had no update bot at all. The gap is that update pull requests never open.
- **Steps:**
  1. Turn on Renovate for deployed-tier repositories, including Docker base images and digests. On the WordPress droplet's repository, that would have flagged the end-of-life base images before the eMudhra advisory did.
  2. Repair the Renovate pull requests that break. A workflow files one node per broken pull request, pointing at it, and mill repairs it. Decided 2026-12-16 from the [Steading wiki](https://github.com/steading-ai/wiki/blob/main/pages/almanac.md), which says almanac doesn't run agents and gives this repair as an example, and it matches [ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md). That waits until a worker meets the [untrusted-input clause](#the-worker-contract), because a repair agent reads CI logs after package code ran. Until then upstream's `almanacs/renovate` can do it as it is, from its own sandbox with no network. Build nothing more on that: the wiki says almanac's first iteration duplicates parts of the suite, and I read an agent harness of its own as one of those parts. How well upstream's repair works is still unmeasured. Its evaluation kept one session, which was correct, and lost five to a harness fault that nobody reran, so rerun it before relying on the repairs.
  3. Either way, repairs are model work, so they run only under the budget rule. Upstream caps each session by tokens, turns, and dollars, but not by the five-hour window.
- **Model:** none in almanac once a worker repairs; upstream's while `almanacs/renovate` does it.

### eval-queue

- **Status:** later. An idea from 2026-11-08, not yet a design. It belongs to workers, not to almanac: an eval run is a node, and a worker takes it.
- **Does:** runs queued plugin evals as work for a worker in hours the budget rule says are free. Evals spend the same five-hour window as everything else. In 2026-09 to 2026-11 they were 0.6% of assistant messages, on six days, and most of them already ran around 02:00, so the saving is small today. The idea stands for when evals grow.
- **Model:** yes, under the budget rule.
- **Needs:** a queue the `claude plugin eval` runner can read. Burst detection excludes eval sessions by their `/private/tmp` project path and the budget rule counts them, decided 2026-11-08.

### container-logs

- **Status:** blocked on per-call logging in brineworks.
- **Watches:** brineworks container logs.
- **Reports:** failures that don't reach an OpenClaw transcript.
- **Model:** none.

## Decided against

- **Telegram alerts.** The issue is the alert.
- **Filing to a public repository.** Issue bodies carry private text.
- **Transcripts from the dev VM.** They are test traffic and would file noise.
- **Work repositories.** I can't reach them from here.
- **Closing a task on a model's word.** An agent can find evidence. Only code that checks the evidence closes a task.
- **Almanac starting agents.** Decided 2026-12-08 in [ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md). Almanac files the work, and workers claim it from the backlog. One agent harness, not one per part of the platform.
