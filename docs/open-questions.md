# Open questions

Questions about [vision.md](vision.md) and [workflows.md](workflows.md) that need my answer. Remove a question when it is answered, and record the answer in the doc it changes.

Open as of 2026-11-08, from the [work pattern review](reviews/2026-11-08-work-pattern-review.md). Two questions from that review, how to treat eval sessions and where repository attribution comes from, were answered the same evening from the transcripts and are recorded in [workflows.md](workflows.md) under session-friction and eval-queue.

## Do bugsink-issues' GitHub issues stay after the move to skift?

Open as of 2026-12-08, from [ADR 0003](adrs/0003-almanac-files-work-workers-claim-it.md). bugsink-issues files a GitHub issue on pickleclaw or brineworks for each unaddressed Bugsink issue, and closing that GitHub issue resolves or mutes the Bugsink issue. Those issues were both the alert and almanac-work's queue. Once skift is the backlog, a node does both jobs.

- **Move them to skift.** One queue for the worker loop, and almanac-work stops reading two systems. Resolve-on-close then watches node completion instead of issue close.
- **Keep them on GitHub.** An issue sits next to the code, a pull request closes it with `Fixes #n`, and someone else could see it. Nobody else reads them today.

Leaning towards skift, because the worker is the only reader and two queues is the plumbing ADR 0003 exists to remove. Decide before the router change in the roadmap's "Next: skift is the backlog".

## Does upstream's Renovate repair fit "almanac files, workers claim"?

Open as of 2026-12-08, a design question for Josh and Ivy to settle in steading-ai/almanac. Upstream's `almanacs/renovate` repairs broken Renovate pull requests by starting agents in a sandbox from inside almanac. That is the per-component agent harness the 2026-12-08 conversation warned against. deployed-upkeep can run it unchanged, or a workflow here can file one node per broken Renovate pull request for the worker loop to repair. The case for keeping it inside: almanac tracks attacker-writable text by type all the way to the agent, and skift only quotes it, so a worker gets plain text. Moving repair out means carrying that protection across the tracker boundary. Settle it there, ideally before the Go rewrite fixes how agents are declared, and before deployed-upkeep picks one.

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
