# Open questions

Questions about [vision.md](vision.md) and [workflows.md](workflows.md) that need my answer. Remove a question when it is answered, and record the answer in the doc it changes.

Open as of 2026-11-08, from the [work pattern review](reviews/2026-11-08-work-pattern-review.md). Two questions from that review, how to treat eval sessions and where repository attribution comes from, were answered the same evening from the transcripts and are recorded in [workflows.md](workflows.md) under session-friction and eval-queue.

## Does upstream's Renovate repair fit "almanac files, workers claim"?

Current call, made 2026-12-08: repair stays an almanac workflow step, and deployed-upkeep runs `almanacs/renovate` as it is. A repair agent reads CI logs after package code ran, which is the most hostile input in the system, and no worker meets the [untrusted-input clause](workflows.md#the-worker-contract) yet. Revisit when a worker does, or when the repair evaluation below gives a reason to. The rest of this entry is how we got there.

Upstream's `almanacs/renovate` repairs broken Renovate pull requests by starting agents in a sandbox from inside almanac. That is the per-component agent harness the 2026-12-08 conversation warned against. deployed-upkeep can run it unchanged, or a workflow here can file one node per broken Renovate pull request for a worker to repair. The case for keeping it inside: almanac tracks attacker-writable text by type all the way to the agent, and skift only quotes it, so a worker gets plain text. Moving repair out means carrying that protection across the tracker boundary. The Go rewrite keeps the same agent model, so this call holds for both.

What the record says, read on 2026-12-08. Repair inside the workflow was a deliberate v0 choice: the PRD puts "integration with an external tracker or worker" out of scope, and the roadmap's M4 says repair moves to a separate worker "if that proves to be the better home, which depends on what M0's evaluation shows about the sandbox and harness". That evaluation barely ran: almanac's coverage doc records one kept repair session, which was correct, and five lost to a harness fault and never rerun. So the move is waiting on data nobody has collected. The guarantees the in-workflow placement buys are deliberate too (principles 3, 5, 6 and 7, R-20 to R-23, ADR 1). mill and skift were created on 2026-09-20, seven weeks before almanac, and almanac's docs never mention mill. Whether two agent harnesses in Steading was a choice, or almanac shipping standalone first, the record doesn't say. Rerunning the repair evaluation is the next step either way.

Things to ask Ivy, because the record can't answer them. None of them blocks the call above:

- Was mill considered as the place repair runs when almanac was designed?
- Did the Go rewrite decide again where repair lives, or carry the Rust shape forward?
- How does she see repair-inside-almanac against the callback-hell worry from the 2026-12-08 conversation?

## Is comment-only enough for farmhand on untrusted input?

Open as of 2026-12-13, with a recommendation waiting for my answer (brined-almanac#70). farmhand reads Bugsink reports that quote transcript text, in a session with network and a GitHub token, which the [worker contract](workflows.md#the-worker-contract) says it shouldn't. This entry used to say the worst an injected instruction could do was shape a comment or a read. That was wrong: a run could also write a file that later ran outside its rules, fixed in #102. An allowlist of commands narrows this kind of hole and doesn't close it.

The options are to accept comment-only until it pushes code, to move the work into a step with no network and no credentials, or to stop it claiming `untrusted-input` nodes.

Recommendation: the second. A [spike](spikes/2026-12-13-farmhand-no-network-case.md) worked one real report that way. A step with no model fetched everything first, every tool call ran in a container with no network and no credentials, and code checked the comment before a dry-run post. farmhand can stay a shell script that calls one small program. Until that ships, farmhand keeps to comments, as an exception that ends then, and pushes no code from a report. Refusing labelled nodes doesn't work, because every report farmhand gets quotes transcript text and older ones lack the label.

Taking reports from skift (brined-almanac#74, built and off by default) doesn't answer this. farmhand claims `untrusted-input` nodes and works them comment-only, as it does the same reports from GitHub. Two things differ, and both belong in the answer:

- The run no longer posts its own comment. Code checks it and posts it, which is one part of the recommendation above.
- skift knows a caller by its tailnet node and not by a token. Once the VM can reach skift (brined-almanac#108), every process on it can, the model's session included, and there is no credential to keep from it. Only the command allowlist stands between an injected instruction and a write to the backlog.

## Where would the budget rule live in mill?

Open as of 2026-12-08, and only if mill fills the worker slot ([ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md)). The budget rule is part of the [worker contract](workflows.md#the-worker-contract), and mill has no rule for holding off while I'm using my own usage window. It backs off when the model provider refuses a request, and its roadmap plans per-run and per-day cost caps that park a run with a gate. The budget rule is a different check: before claiming, is anyone working, and am I in a burst. Options are a check mill runs before each claim, configured per worker, or a gate the worker can't pass while the rule says no. The first keeps the claim loop simple and matches how `scripts/budget-check` works today. Settle it in mill, with Ivy, before mill takes work here.

## Where would mill run for this work?

Open as of 2026-12-08, and only if mill fills the worker slot. mill runs today on Steading's `core` host, with a sandbox that needs host roles homestead provides (a storage volume, a machine service, egress rules). farmhand runs on the almanac-runner VM on the Mac. The choices are picklelab, which already runs skift for this backlog, or the runner VM. Either needs the roles mill's sandbox expects, or a lighter sandbox mode for a personal host.

## What signals say a repository is in use, not just in development?

Dormant stays declared (see [workflows.md](workflows.md) "Repository tiers"). Computing it later needs usage signals per repository. What is observable from the Mac today, checked 2026-11-08:

| Repository or thing | Usage signal | Observable from the Mac |
|---|---|---|
| pickleclaw, brineworks | Brent's transcripts show messages received | Yes, the puller already fetches them |
| cq | The index file's modification time | Yes, `~/Library/Caches/cq/index.duckdb` |
| pickled-claude-plugins | Skill and hook invocations in my transcripts | Yes, through cq |
| picklehome watchdogs | systemd timer last-run | Only through a host-state report |
| WordPress sites, hobby web apps | HTTP access logs or site checks | Only through a host-state report |

What I have to supply: there is no `local/tiers.toml` yet, so no repository is declared in any tier. The list of deployed-tier repositories, with what each one does when it is in use, is the context this question waits on. Without it the table above cannot be completed, and computed dormant has nothing to compare against.

## What does session-friction need from cq?

cq is the tool, decided 2026-11-08. Checked against cq v0.11.0 on origin/main:

- **Already there:** `--no-reindex`; smart sync that try-locks the index and skips the sync when the lock is busy; recreation serialized through `index.lock`; a thread and memory cap per process; staleness reported on stderr. The 2026-11-08 hang came from a v0.7.0 binary that predates the cap, not from a gap in v0.11.0.
- **Integration points still to build:** a repository column derived from each message's `cwd` and tool-call paths, since `project` alone is "github.com" for most recent sessions; a daemon-friendly way to query without owning the index, or a scheduled export.
- **Ops:** the index sync on a schedule so the daemon never triggers one; the memory cap sized beside the compose stack.

Open part: whether the repository column and the export mode are cq features or almanac-side SQL over cq's existing views. Both work; the first helps every cq user.
