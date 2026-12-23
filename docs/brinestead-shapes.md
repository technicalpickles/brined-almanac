# Three shapes for brinestead

Status: **A was picked**, 2026-12-23, with skift's management moving here as far as it can. [ADR 0005](adrs/0005-brinestead-composes-the-factory.md) records the decision. This page keeps the options as they were weighed.

All three keep the engines in steading-ai and keep ADR 0003: almanac files work, workers claim it, and neither calls the other.

## A. The instance repo (recommended)

This repository, renamed. It holds everything that exists only for the factory. Shared homelab services stay in picklehome and agent config stays in dotfiles. brinestead keeps one table saying where those are.

```
brinestead/
  docs/factory.md   what the factory is, and the registry of pieces living elsewhere
  almanac           src/ (the binary keeps the name brined-almanac)
  workers           farmhand, mill/
  policy            budget.toml, tiers.toml, hosts.toml
  operator          .claude/skills/{almanac-lead,mill-lead}
```

The tree shows roles, not a file move. No directory needs to move to adopt this.

- For: no code moves, and one owner for each piece.
- Against: a change to the skift server still happens in picklehome.

## B. A thin composer beside the almanac

`brined-almanac` stays what its name says. A new `brinestead` repository holds workers, hosts, policy, runbooks and the registry, and pins the almanac image.

- For: no rename, so none of the state risk. The almanac stays easy to read as an example of building on upstream.
- Against: farmhand and mill move out, a change often spans two repositories, and it isn't the rename you asked for.

## C. brinestead owns its deploys

A, plus the skift server deploy moves here from picklehome. Bugsink stays where it is, as a more general piece of the stack.

- For: one place deploys the whole factory.
- Against: picklehome's deploy library and backups would be duplicated or shared across repositories, and this repository is public.

## Why A

The test is who else uses a piece. Bugsink, Woodpecker and picklelab's backups serve more than the factory, so they stay with the homelab. Everything that only the factory uses is already here, so A is mostly a matter of saying so. C can follow A later, one service at a time. B is the right pick if "brined-almanac, the almanac" is worth keeping as its own thing.

## What no shape settles

- **The operator surface.** `almanac-lead` and `mill-lead` neither file work nor claim it. The ADR should name them as a third part, the way you run the factory, so they don't blur ADR 0003.
- **A machine-readable registry.** A table in `docs/factory.md` is enough until something needs to read it.
