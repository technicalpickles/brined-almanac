# brinestead

Start with [README.md](README.md) for what this is and the guardrails, and [docs/vision.md](docs/vision.md) for why.

## Upstream is shared, not someone else's

brinestead (formerly brined-almanac) builds on [steading-ai/almanac](https://github.com/steading-ai/almanac), part of Steading (with skift, mill and thicket). Ivy and I collaborate on it: I have push and triage there and land PRs myself (the tracker `Resolve` effect, hyphenated workflow names, skift tracking).

- A design question upstream is one for me and Ivy to settle together. Don't call it "Ivy's call" or "the maintainer's decision", and don't hold a change back waiting for her permission. Make the recommendation and plan the upstream work as mine to drive: an issue, a PR or an ADR.
- "For me and Ivy to settle" must not turn into a softer gate. Read her intent from the record first (ADRs, PRD, roadmap, commits), make the call, and write it down as the current call with when to revisit. Questions the record can't answer go to her as a separate list, and none of them blocks the call.
- The repo is public, so anything posted there (issue, comment, PR) gets a draft for me to read first. That's a publishing rule, not an ownership one.
- The Go module path is still `github.com/ivy/almanac` and the old `ivy/almanac` URLs redirect, so leave import paths alone. In prose, say `steading-ai/almanac` or "upstream almanac".
- Dated plans, specs and reviews under `docs/plans/`, `docs/design/` and `docs/reviews/` were written when I was a downstream contributor, and some still frame upstream that way. They're history. Go by this file.
