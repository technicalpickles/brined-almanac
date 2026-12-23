# 5. brinestead composes the factory

## Status

Accepted 2026-12-23. Nothing has been renamed or moved yet. It changes the introduction of [vision.md](../vision.md) and leaves [ADR 0003](0003-almanac-files-work-workers-claim-it.md) as it is.

## Context

This repository started as a set of almanacs. It now also holds two workers (farmhand, and mill's config, tick and VM), the budget rule, the list of hosts and repository tiers, the runbooks, and the skills I use to operate all of it. The name and the docs still describe an almanac.

The rest of the factory is spread out. The engines are Steading's. skift, Bugsink and Woodpecker run on picklelab from picklehome. Agent config lives in dotfiles. [The inventory](../brinestead-inventory.md) lists every piece.

A factory is the way work gets done, written down. Building is one part of it. It isn't a single interface that replaces using an agent directly, it isn't work with no person in it, and it doesn't ask me to stop thinking.

## Decision

- **This repository becomes brinestead, my instance of the factory.** It owns what runs, where it runs, what it may spend, and how to operate it.
- **Engines stay upstream** in steading-ai. brinestead pins versions of them.
- **Three parts, one boundary.** Almanac files work. Workers claim it. The operator (`almanac-lead`, `mill-lead`, the runbooks) is how I look at both and answer them. Almanac and workers still never call each other.
- **A piece belongs here when only the factory uses it.** Shared homelab services stay in picklehome, and per-machine agent config stays in dotfiles.
- **skift passes that test, so brinestead takes over what it is and how it's operated.** picklehome keeps how things run on picklelab.

| brinestead owns | picklehome keeps |
|---|---|
| compose files and image pins | the `deploy-skift` recipe and a thin `deploy.sh` |
| the nightly snapshot script and its units | the systemd unit that wraps `op run` |
| password rotation, upgrade and restore procedures | the 1Password item and `.env.template` lines |
| who may call skift: principals and their tailnet nodes | the tailnet policy, one file for the whole tailnet |
| the service documentation | restic backup of `/srv/data`, sudoers, the deploy lock |

- **picklehome deploys brinestead's definition at a pinned commit.** brineworks-server and openclaw already deploy code from other repositories with `checkout_ref`. skift does the same, with a pinned SHA where those two track `main`. `checkout_ref` only takes a branch today, so it has to learn to take a commit first.
- **Bugsink stays in picklehome.** It's a more general piece of the stack. So is Woodpecker.

## Consequences

- A skift upgrade takes two merges: the new image pin here, then the new SHA in picklehome. That is the price of the next point.
- A compose file can mount anything on picklelab. This repository is public and workers may one day open pull requests on it, so a merge here must not reach picklelab by itself. The pin is that gate.
- picklelab's state does not move. The compose project stays `skift`, and data stays under `/srv/data/skift`.
- skift holds my whole backlog, personal projects included, and cloud sessions reach it too. brinestead now operates something wider than the factory.
- No secret or credential path moves into this repository.
- Nobody has restored a skift snapshot on this setup. brinestead inherits that gap, and a restore drill comes with the move.

## Options rejected

- **A new, thin repository beside the almanac.** It avoids the rename, but farmhand and mill would move out and a change would often span two repositories.
- **Move the whole deploy here, host plumbing included.** The deploy lock, sudoers and backups serve every service on picklelab. A second copy would drift.
- **Operate from here and leave skift's definition in picklehome.** The smallest move, but the version and the runbook would describe files kept somewhere else.
- **Track `main`, like the other two services.** One merge instead of two, with no gate between this repository and picklelab.

## When to revisit

When a second service wants the same move, when brinestead declares itself fair game for a worker, or when picklelab is no longer the only host skift could run on.
