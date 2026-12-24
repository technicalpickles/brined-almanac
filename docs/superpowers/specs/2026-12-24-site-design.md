# A website for brinestead

**Status:** design, 2026-12-24. Waiting for my review.

## Goal

Show how brinestead works to people who will never read this repository's docs. The site has two
pages, both published from this repository to GitHub Pages:

| Page | For | It answers |
|---|---|---|
| The loop, at `/brinestead/` | Me, people who work on Steading, and people already deep in AI coding agents | How does work keep moving when I'm not there? |
| How I work, at `/brinestead/how-i-work/` | Curious people outside that group | What is it like to work this way, and what do I keep for myself? |

The loop page ships first. How I work links into it, so it needs the loop page to exist.

It succeeds when:

- A reader of the loop page can say who files work, who does it and who decides, without opening
  the docs.
- A reader of How I work follows it without knowing any project name.
- Nobody comes away thinking more is running than is.

## The loop page

It assumes the reader knows what an agent, a usage limit and a pull request are. It explains
almanac, skift, farmhand, mill and Bugsink in one line each, where each first appears.

### 1. The problem

I work in bursts, and things go stale between them. Two numbers from the
[work pattern review](../../reviews/2026-11-08-work-pattern-review.md) carry it: a burst usually
lasts a day or two, and the quiet after it is usually about three days.

### 2. One failure, twice around

The center of the page is one real case. Brent, my OpenClaw bot, kept getting calls to its
scheduling tool rejected. The case went around the loop twice, and the two laps ended differently:

| When | What happened | Who |
|---|---|---|
| Nov 10 | Almanac files an issue: 7 failed calls | code |
| Nov 11 | Triage finds the cause. The bot was copying a field from the tool's output back into its input | model |
| Nov 12 | A fix merges, and the issue is closed as completed | me |
| Nov 21 | The same group of errors gets a new event, so almanac files it again as a regression | code |
| Dec 7 | farmhand, running unattended, finds a different and harmless cause. The bot had already recovered by itself. It recommends closing with no change | model |
| Dec 9 | The issue is closed as completed | me |

Dates are UTC, and the page says so. farmhand was still called almanac-work on Dec 7, and the page
uses today's name.

The second lap is the reason to use this case. The worker's answer was that there was nothing to
build, and it still left the close to me.

The gap from Nov 21 to Dec 7 stays on the page. farmhand's VM was only designed on Dec 6, and
hiding the wait would make the loop look faster than it was.

Each step shows its date, what happened, what it left behind (an issue, a comment, a pull request),
and a mark for who acted: code, model or me. The marks use a word and a shape as well as a color.
The steps are a plain ordered list in the HTML. A small script adds next and previous buttons, and
without it the whole list shows.

### 3. The ideas worth taking

Three, each with a sentence on why and a link to where it's written down:

- **Almanac files work, workers claim it, and neither calls the other.**
  [ADR 0003](../../adrs/0003-almanac-files-work-workers-claim-it.md)
- **Workers wait for me to be idle.** The example is a real line from farmhand's log:
  `skip: a transcript was written 4m ago; window 07-24 needs 30m`. The numbers are in
  [`budget.toml`](../../../budget.toml).
- **A model's opinion never closes anything.** The [worker contract](../../workflows.md#the-worker-contract)
  says a worker writes down its result, and code-checked evidence or a person closes the finding.

### 4. What's real today

A table of every piece, with one of three states: **running**, **built, off** or **planned**. Each
row has the date someone last checked it. These are the starting rows:

| Piece | State | Basis |
|---|---|---|
| almanac | running | Scans in prod's log, 2026-12-24 |
| farmhand, comments only | running | Both timers fired, 2026-12-24 |
| skift as the backlog for tasks | running | [Roadmap](../../roadmap.md), live since 2026-12-10 |
| farmhand claiming from skift | built, off | [Workflows](../../workflows.md#farmhand) |
| mill opening pull requests | built, off | [mill-tick](../../mill-tick.md) |
| farmhand reading reports with no network or credentials | planned | [Open questions](../../open-questions.md) |

The last row is a known gap, and the page says so in plain words: farmhand reads text a stranger
could have written, in a session that has the network and a GitHub token. It only comments, and a
command allowlist narrows what it can run.

Threat model: the worker contract counts any raw text an attacker could have written as hostile,
transcript lines included. This gap is already public in the docs linked above.

### 5. Go deeper

Links to the vision, the ADRs, the workflow catalog, and almanac, skift and mill upstream. It ends
with a link to How I work once that page exists.

## The How I work page

This is a first-person essay with no diagram. It names no project until the end, where it links to
the loop page. The outline:

1. **What a burst looks like.** Several agent sessions at once, usually across six or seven
   projects in a day, then days of quiet.
2. **What went wrong with that.** Work stopped when I did. On 2026-11-08 I had 242 parked handoffs,
   and 167 were older than 30 days. I was writing notes to myself that nobody read.
3. **What I hand off.** Noticing, first drafts, and gathering evidence.
4. **What I keep.** Deciding what is worth doing, what merges, and what gets closed.
5. **What still doesn't work.** Reports can wait weeks, and the part that opens pull requests
   isn't on yet.
6. **How it runs underneath.** The link to the loop page.

An agent drafts it in my voice from `docs/vision.md` and the review, using only facts already in
those two. It doesn't invent feelings or anecdotes. I edit the draft, and it doesn't merge until I
have.

## How it's built

A small Go program writes static HTML. Go, its TOML parser and CI for both are already here, so the
site adds no dependency.

```
site/
  site.go        reads the data, checks it, renders the pages
  site_test.go
  loop.toml      the steps and the status table
  templates/     loop.html, how-i-work.html, and the shared layout
  static/        one stylesheet, one script
cmd/site/        writes the site to a directory
```

- **`loop.toml` holds what changes.** The case and the statuses live there, and the prose lives in
  the templates. A better case later replaces the data and leaves the page alone.
- **Bad data fails the build.** That covers an unknown state or actor, a status with no checked
  date or basis, steps out of date order, and a link to a file that isn't in this repository.
- **The pages load nothing from another site.** No analytics, web fonts or CDN.
- **Links between pages are relative**, so the site works from a local directory and under
  `/brinestead/`.
- **`mise run site`** builds to a gitignored `dist/site` and serves it locally.

A new workflow, `.github/workflows/site.yml`, builds the site on pull requests that touch it. On
`main` it also publishes, with Pages permissions on the publishing job alone. Actions are pinned by
SHA like the ones in `ci.yml`.

My Pages sites are served from technicalpickles.com, so the address should be
`technicalpickles.com/brinestead/`.

## What stays out

The [README's rules](../../../README.md#what-never-goes-in-this-repo) apply to the site. Two more
come from the case being in a private repository:

- The page describes the errors in its own words. It never quotes an issue, a comment or an error
  message from `pickleclaw`, and doesn't link there, since readers would get a 404.
- It gives dates, counts and outcomes only.

`scripts/check-forbidden` already covers the site's sources, since they are tracked files. The site
workflow runs it over the built pages too. CI has no copy of the private strings, so there it checks
patterns only. The commit and push hooks check both.

## Testing

- `go test` covers each way the data can fail, and that the built loop page has every step and
  status in it. The existing `hk check` in CI runs it.
- Before each page's pull request is ready, open it in a browser at desktop and phone width, in
  light and dark, with the keyboard alone, and with JavaScript off.
- After the first publish, load the live address and follow every link.

## Delivery

1. The loop page, the generator and the workflow, in one pull request.
2. Turn on Pages for the repository, set to deploy from GitHub Actions, and then merge that pull
   request. The merge makes the site public, so both wait for my go-ahead. Pages goes first, because
   the publishing job fails without it.
3. How I work, in a second pull request.
4. A link to the site at the top of the README and in the repository's website field.

## Options rejected

- **The Steading site builder.** `stead.ing` already draws a run step by step, and that display is
  worth learning from. It only builds registered Steading projects at `<project>.stead.ing`, and
  brinestead is my instance, not a Steading project.
- **Jekyll.** Pages supports it with no build code, but previewing it locally adds Ruby, and it
  wouldn't reject a bad status.
- **Publishing all of `docs/`.** Those pages are written for me and my agents. The site links to
  them on GitHub.
- **A live dashboard.** It would publish my backlog and when I'm at the keyboard.
- **A recording.** It goes stale, and it can show private text.

## When to revisit

When mill delivers its first real pull request here, since that is a better case to show. Also when
How I work outgrows brinestead, which is when it moves to my main site.
