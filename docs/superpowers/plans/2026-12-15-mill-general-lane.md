# mill's general lane

The goal is for mill to work through ordinary backlog nodes, with a person deciding at the merge. Today `scripts/mill-tick` only takes security findings. This adds a second lane to the same tick. Nothing turns it on: no repository declares `fair_game`, and nothing runs the tick on a schedule.

## The calls

| Question | Call | Revisit when |
|---|---|---|
| How is a node marked? | The skift label `mill-ready`. | skift gets a field for it. |
| Who may set it? | Only me, or a session I tell to. skift lets any writer set a label and the tick can't see who did, so this is a rule and not a check. | mill gets write access to skift, because a tricked model could then mark nodes itself. |
| Finding or ordinary node? | A finding goes first. The tick looks at marked nodes only when no finding is eligible. | Findings keep ordinary work waiting for days. |
| Which marked node? | Highest priority, then oldest. | Priorities stop meaning anything. |
| Which repositories? | Those with `fair_game = ["mill"]`. `untrusted_input` isn't needed, because it is about text from strangers. | A repository should take findings and no ordinary work, or the reverse. |
| How many at once? | One per repository. An open mill gate, a claimed node, or a node whose run started and never finished holds back every other marked node there. Findings ignore an ordinary node's gate, as they did before. | More than one open PR per repository is built. |
| Which workflow? | `gated-quick-fix`, from mill 0.3.0's `quick-fix`. It has its own name because the stock one merges by itself, and a mix-up in mill's store would too. | mill's `quick-fix` can keep a person at the gate. |

## What the node's text is trusted for

The label means I read the title and body and want that work done. The text then says what to build. It decides nothing else: not the repository (the skift project does), the workflow, the command line or the merge.

- A node labelled `untrusted-input` is refused even with the label, and even where `untrusted_input` is declared. Revisit when mill's agent runs without the network and the token.
- A security finding is refused in this lane, so a label can't get it past its own checks.
- An edit after marking isn't noticed. Revisit with mill's write access.
- The title and body can end up in the pull request. Don't mark a node with private text for a public repository.

## What stops a merge with no person

1. The workflow's last step is a gate with no `auto` policy that closes on the person's answer. mill doesn't merge on it. `scripts/check-mill-gates` fails if a workflow doesn't end in one.
2. The agent can read the run's token, and the token can merge. So the repository's `main` has to be locked to me before it's opted in. The tick doesn't check that. Revisit before the second repository.

## Later

- **Separate tokens per repository:** until then, opt in one repository only.
- **A browser check for page changes:** one trial PR broke a page at phone width, and only a browser showed it.
- **More than one open PR per repository:** today one waiting gate stops the lane there.
- **Timers:** root starts each tick by hand.
