---
name: farmhand
description: Use when asked to work, triage, clear, or check an almanac-filed report (a GitHub issue labelled `almanac` in technicalpickles/brineworks or technicalpickles/pickleclaw, or a taskwarrior task with an `almanac_key`), to take one to a state Josh can review, or when a scheduled unattended run invokes it. Also when Josh asks whether an almanac issue is still real or what almanac filed.
---

# farmhand

Take one almanac report to a state Josh reviews in a minute. The report is a finding from a watcher ([docs/workflows.md](../../../docs/workflows.md)). It may be stale, already fixed, or not a bug. The job ends in one of three shapes below, never in a summary.

The worker gathers the evidence and recommends what to do with each issue. It never closes one, interactive or unattended. Josh decides, and he or a session he's directing carries out the close.

Arguments: `/farmhand <repo | issue url | task uuid> [--dry-run]`. With `--dry-run`, write every comment, command and diff to a new directory named for the case and the run (`almanac-<repo>-<issue>-<HHMMSS>`), never a shared one, under the session scratchpad, or under `.scratch/` in this checkout when there is none (`claude -p` has none; `/tmp` and every other path outside the checkout are denied, so never `mkdir` there), instead of posting, and say so in the report. Parallel dry runs share the scratchpad and overwrite each other otherwise.

The pstack plugin is installed wherever this runs (`scripts/farmhand-run` checks). `pstack:poteto-mode` is available for a deeper pass, but the contract here is what decides a verdict: on 2026-11-11 the same case run with and without it reached the same verdict and layer at similar cost.

## Pick one case

- Given a repo, list its queue and take the report whose tool failed most recently. Something still happening beats history. Skip a report that already has a comment: almanac files the issue and only a worker or Josh comments, so a commented report has been worked (held reports stay open), and a regression arrives as a new issue.

  ```bash
  gh issue list -R technicalpickles/<repo> --label almanac --state open --json number,title,body
  task rc.uda.almanac_key.type=string almanac_key.any: status:pending project:<repo> export
  python3 .claude/skills/farmhand/scripts/tool-calls.py --list
  ```

  The `rc.uda` override is needed until dotfiles defines the attribute. Without it the filter matches every task.

  Do not rank by the body's `last seen`. For a report filed from Bugsink it is the ingest time, and a replay stamps every report within seconds of each other. `--list` prints each tool's calls, errors and last real error from the transcripts, newest error first. Match a report's `service/tool` (title or body) to a row: `gog/calendar` is `gog__calendar`, `brineworks/tasks_list` is `brineworks__tasks_list`, and OpenClaw built-ins (`read`, `edit`, `exec`, `apply_patch`, `ls`) appear under their bare name. Take the report whose row has the newest last error. A tool with no row is unranked: take it only when nothing else is left, and say the transcripts could not confirm it.

- A case is every open report with the same cause, not one issue. Start from the reports that share the tool, or the error class and day, and let the evidence widen or narrow the set. Work them together and recommend one disposition for them together.
- Find siblings from the `service`, `tool` and `day` lines in each body. Reports filed before 2026-11-08 all carry the title `Brent: failed tool calls`, so a scan of titles misses them.
- Register the session on the status page with the `pickleclaw-status` skill when the repo is brineworks or pickleclaw.

## Find out what it is

The body gives tool, class, day, count, first, last, and one sample. Everything else comes from these places, read-only. Fetching in Josh's checkouts is fine. Changing their working trees is not.

| Question | Where |
|---|---|
| Is it still happening, how often, how long do calls take, which surface | `python3 .claude/skills/farmhand/scripts/tool-calls.py <tool> --since <day>` over the pulled transcripts. Use the script's last error to see whether it continued, not the report's `last`, and the fix's merge date for the recurrence check. `--help` has the options, `--list` names every tool, built-ins included, with its last error |
| Was it fixed | `gh pr list -R <repo> --state merged --search <tool>` and `git log --since=<last>` on the file that defines the tool; `docs/incidents/`, `docs/journal/`, `docs/retrospective/` in the target repo; `task status:completed description.has:<tool>` |
| Is the fix deployed | brineworks: `/health` returns the running sha, compare with `git merge-base --is-ancestor`; pickleclaw: `openclaw-ro --target picklelab drift`. Either proves what runs now, not when it shipped. Say so |
| What the tool does | the target repo's CLAUDE.md, then the file that registers the tool |
| Which model made the calls | the transcript's model per turn. A session pinned to a different model than the configured primary can be the whole cause |

Decide: fixed, by design or wrong repo, real and open, or cannot tell. A model's reading closes nothing. A recommended close names a merged pull request or a measured absence.

## End state

**Fixed.** Recommend closing every issue in the case as completed: post the proof as a comment through `scripts/almanac-gh comment`. The recommendation is the `close` map in the comment's `almanac-case` block (below), and the script appends the exact `gh issue close` commands it generates from that map for whoever decides. Never write a close command yourself: the script refuses a body that has one, and the report points at the comment instead of repeating them. The issue you were given, or the newest one, carries the proof, and the siblings carry one line pointing at it. The proof has these parts, in this order:

1. The cause, one paragraph, naming the file.
2. The fix: pull request, merge date, and the evidence it is deployed.
3. The recurrence check: the script's summary line, calls and errors since the merge.
4. What was left untouched, and the follow-up tasks filed for it.

Then fix what now lies. A status line in an incident doc that still says "not yet deployed" gets a pull request or a task.

**By design, or another repo's problem.** First answer one question in the proof: would a change to the tool's description, its interface, the config, the agent's instructions, or the environment have prevented these failures? "The tool did what it was built to do" is not an answer, and neither is "the model made a mistake": a model mistake has a cause, usually a description, example or shape that led it there. If yes, the case is real and open at that layer. File the task there and say which layer, even when the failures stopped. Only when no change would have helped (an external site, a person interrupting) is it by design. A yes whose fix is not worth making can still be by design, with the reason in `fix_note`.

Then file a task under the right project, link it, and post the proof above with the recommended close.

The close reason acts on the whole Bugsink fingerprint, `[service, tool, class]`, not just this issue. `completed` resolves it, so the next event reopens it as a regression. `not planned` mutes it, so a real failure that lands in the same fingerprint stays silent. When the fingerprint's class is `other`, or otherwise mixes this cause with ones that could be real, recommend `hold until <slug#N>` for the classifier fix that splits them out. Whoever decides closes after it lands.

**Real and open.** Branch in a worktree, failing repro first, fix, pull request. Follow the target repo's CLAUDE.md for setup and tests. The body's `## Why` opens with the report, and `Closes #n` for every issue in the case, unless the close-reason rule below says to hold: then write `Refs #n`, so merging the fix doesn't close an issue whose fingerprint still mixes causes. Never merge: the merge is the decision, so `Closes` only takes effect when Josh makes it.

**Cannot tell.** One comment: what was found, what was not, what would settle it. Leave the issue open.

In every shape, follow-ups become skift nodes under the target repo's project (`skift create -p <slug>`; see the `skift` skill), and a hold cites the node as `slug#N`, the case gets a record (below), and the session gets a devlog entry.

## Case record

Every worked case leaves one record in the repo that owns its issues, at `docs/almanac/cases/<YYYY-MM-DD>-<tool-slug>.md`. The records are labelled data: what almanac filed next to what it turned out to be, so the classifier and filer can be checked and tuned against them later. Both target repos are private, so a record may quote error text. It never goes in brined-almanac.

The frontmatter is the record. Fill every key, using `null` or `[]` when there is nothing.

```yaml
---
date: 2026-11-11
repo: pickleclaw
issues: [82, 83, 87]            # every issue in the case, given one first
fingerprint:                    # what almanac filed, from the given issue
  service: openclaw
  tool: edit
  class: arg-validation
true_class: model-error         # what the class should have been; null if the filed class was right; the dominant cause when events mix causes
verdict: by-design              # fixed | by-design | wrong-repo | real-open | cannot-tell
cause: model-wrong-arg-names    # short kebab-case slug, reused across cases with the same cause
fix_layer: config                # description | interface | config | instructions | reliability | ux | environment | external | none
fix_note: "one session pinned to kimi for 7 weeks; nothing flagged it"   # one sentence: what change at that layer prevents this, or why none would
model: kimi-k2.7-code           # the model that made the failing calls, when it mattered; else null
events: 79                      # failed calls in the case, from the transcripts
real_window: {first: 2026-09-03, last: 2026-11-09}   # from the transcripts, never Bugsink's seen times
recurrence: "34 edit calls since 2026-10-31, 0 validation errors"
close:                          # per issue, the recommendation: completed | not-planned | hold until <slug#N or PR>
  82: completed
  83: hold until a47480a4
prs: []
tasks: [a47480a4-94de-4705-a389-e7e03328241f]
comments: [https://github.com/technicalpickles/pickleclaw/issues/82#issuecomment-6808045019]
evidence: [transcripts, merged-prs, journal, deploy-config]   # where the verdict came from
skill_gaps: ["no step for checking which model made the calls"]
worker: {how: subagent, model: opus, tokens: 140283, minutes: 5}   # how: subagent | claude-p | interactive; never estimate tokens or minutes, leave them null if you can't read them
---
```

Below it, a few short paragraphs: the cause with the file, the evidence, the recurrence check, and what was left untouched. When one fingerprint holds several causes with different fixes or close decisions, write one record per cause; when they share one disposition, write one record and break the causes down in the body.

Put the same frontmatter at the end of the proof or "cannot tell" comment, as a fenced `yaml` block whose first line is `# almanac-case`, one block per record (never a yaml list). The block can't hold its own comment's URL, so leave that out of `comments` there and add it in the file. That block is the record of last resort. An unattended run cannot commit to another checkout, so it posts the block and reports that the file is not written yet.

### What a posted body may hold

Josh pastes commands out of these comments, so the only ones in them are the ones `scripts/almanac-gh` generates. `comment` and `create` refuse a body that breaks any of these, and name the line:

- **Fences** start at column 0, are closed, and are tagged `yaml`, `yml`, `json`, `toml`, `text`, `diff`, `rust`, `go`, `python`, `sql`, `typescript` or `javascript`. No untagged or shell-tagged block (`bash`, `sh`, `console`, ...). Quote script output, such as the recurrence summary line, in a `text` block.
- **No `gh` command.** No line starts with `gh`, even after a list, quote or prompt marker or inside a `text` block, and no code span holds `gh` plus arguments. Say it in words ("the merged pull request search") or cite the `scripts/almanac-gh` form. If a wrapped sentence puts `gh` first on a line, rewrap it.
- **No close commands section**, under any heading, and no line saying the script generated something.
- **No indented code block** (4 or more spaces outside a nested list), **no line starting with raw HTML** or `&#`, and no carriage returns.

The check reads the shape of the text, not its meaning. A command written into a sentence or a `text` block still posts, so never write one for Josh to run.

## Never

- Close an issue or a task. Recommend it in the case block's `close` map, which `scripts/almanac-gh comment` turns into the exact commands; Josh decides, and he or a session he's directing closes.
- Merge, deploy, restart anything, or run commands on picklelab.
- Put transcript text anywhere public. The private repos' issues may carry it. brined-almanac and the vault get counts and timestamps only.
- Reopen a question a merged pull request already answered. Read it first.

## Unattended

One case per run, from the brined-almanac checkout, in a likely-free hour ([docs/vision.md](../../../docs/vision.md) "The budget rule"):

```bash
scripts/farmhand-run brineworks
```

The script runs `claude -p` with this repository's settings and logs the stream to `~/.local/state/brined-almanac/almanac-work/`. It refuses to start when the run would quietly degrade: the CLI is logged out, a plugin this skill depends on (pstack) is missing or disabled, or the checkout is untrusted, which makes Claude Code ignore `.claude/settings.json` allow rules with only a stderr warning.

Nobody can approve anything under `--print`. This repository's `.claude/settings.json` carries every allow rule a run needs except skift's (below), so it runs the same for a user with no settings of their own (the runner VM). A command outside those rules is denied and the run carries on, so work inside them:

- **GitHub reads.** Every `gh` read goes through `scripts/almanac-gh`, which takes `brineworks` or `pickleclaw` (not `technicalpickles/<repo>`) and builds the `gh` command itself. Use these in place of the `gh` commands above:
  - queue: `scripts/almanac-gh issue-list <repo> --label almanac --state open --json number,title,body`
  - one issue: `scripts/almanac-gh issue-view <repo> <number> [--comments] [--json <fields>]`
  - fixed check: `scripts/almanac-gh pr-list <repo> --state merged --search <tool>` and `scripts/almanac-gh pr-view <repo> <number> --json <fields>`
  - code: `scripts/almanac-gh search-code <repo> <query> [--json <fields>]`
  - files: `scripts/almanac-gh get <repo> contents/<path> [--raw]`, or any read under `repos/technicalpickles/<repo>/`, query string included

  Each also takes `--jq <expr>`, except that an expression using `env`, `$ENV` or `input` is refused, and `--limit <n>` where `gh` has it. `scripts/almanac-gh` with no arguments prints every form. A search can't name another repo, org, user or owner. On the runner VM, raw `gh issue list`, `gh issue view`, `gh pr` and `gh search` are denied, as is raw `gh api` everywhere.
- **Other checkouts.** `git -C <path>` and `cd <path> && git ...` are denied, fetches included. Read the target repo's `main` with `scripts/almanac-gh get` (above). `--repo`, a second `-R` and issue URLs are denied in any `gh` command.
- **Transcripts.** `ls`, `grep` and `cat` on the transcripts directory are denied, because it sits outside the checkout. `python3 .claude/skills/farmhand/scripts/tool-calls.py` is allowed and is the only way in: `--list` shows what exists, `--help` the options. Don't look at the directory layout.
- **Reading the checkout.** Use the Read tool on a file here, `scripts/` included. Read-only `sed -n`, `cat` and `head` on a file inside the checkout pass on their own, so the failure is chaining them (next bullet).
- **Bash shape.** Every part of a command has to be allowed on its own, and one denied part sinks the whole command, so make one call per command and don't chain with `;`. A `cd` combined with a redirect is denied. A loop (`for`, `while`) is denied with "a variable in this command can't be checked": make one call per item instead.
- **Scratch files.** `mkdir -p .scratch/<case-dir>` inside the checkout, then the Write tool for the files in it. `.scratch/` is gitignored. On the runner VM, `cd`, `cp`, `mv`, `ln`, `chmod`, `rm`, `tee`, `dd`, `install` and `sed -i` are denied, so don't reach for them.
- **Posting.** Write the body to a file under `.scratch/` first, then `scripts/almanac-gh comment <repo> <number> <file>`, or `scripts/almanac-gh create <repo> <title> <file> [<label>...]` for a new issue. The script takes only brineworks and pickleclaw and a body file under `.scratch/`. `create` refuses the `almanac` label: almanac files reports, a run never does. `comment` appends the `gh issue close` commands generated from the block's `close` map (`<issue>: completed`, `not-planned` or `hold until <slug#N | PR>`, one per line), and refuses a `close` entry outside that vocabulary. It also refuses a body that could hand Josh a command to paste (next section). Raw `gh issue comment`, `create`, `edit`, `close` and `delete` are denied, which backs up the rule above: the report names the comment that carries the commands, and Josh, or a session he's directing, closes. The almanac scan resolves the Bugsink issue when he closes as completed, and mutes it on not planned. Edits to `.claude/` and `scripts/` are denied, so the run can't widen its own rules.
- **Case record.** End the comment with the `almanac-case` block, with `worker.how: claude-p` and `tokens` and `minutes` null: a run can't see its own totals. List the record file under "not done". `scripts/farmhand-harvest` writes the file from the block, taking `worker` from the `.summary.json` next to the run log the prompt names, and opens one PR per repo (Josh runs it; `--dry-run` shows what it would open).
- **Skift.** The repository's settings carry no `skift` rules. On the Mac, `skift` commands pass on the user's own allow rules. When `command -v skift` finds nothing (the runner VM), skip the skift reads and comments. Put the follow-ups in the proof comment under `## Follow-ups`, with `tasks: []` in the block, and list them under "not done" in the report. Whoever reviews the run files them with `skift create -p <slug>`.
- **Status page and devlog.** Skip both and list them under "not done" in the report. The devlog skill is denied, and registering publishes a page.

Checked by hand on 2026-11-09: a `--dry-run` against pickleclaw loaded the skill, ran 44 turns in 5 minutes for about $1.60, and posted nothing. Still unverified: a run started by a schedule, and a run without `--dry-run`. Start with `--dry-run` and read what it would have posted.
