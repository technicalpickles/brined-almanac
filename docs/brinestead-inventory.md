# The factory, piece by piece

Status: draft, 2026-12-23. "Fate" follows [ADR 0005](adrs/0005-brinestead-composes-the-factory.md). VMs, picklelab itself and GitHub settings were not looked into.

**Move** means brinestead owns it. **Reference** means it stays where it is and brinestead lists it. **Out** means it isn't part of the factory.

## Already here

| Piece | Where | Fate |
|---|---|---|
| Almanac workflows and providers (Rust) | `src/` | stay, this is the running almanac |
| Go port, to replace the Rust | `cmd/`, `brine/`, `wiring/` and friends | stay for now. Removing it is its own decision |
| Prod stack, deploy, restore | `compose.prod.yaml`, `scripts/deploy` | stay |
| farmhand worker and its VM | `.claude/skills/farmhand`, `scripts/farmhand-*`, `runner/` | stay |
| mill config, workflows, tick and VM | `mill/`, `scripts/mill-*` | stay |
| Budget rule, tiers, hosts | `budget.toml`, `tiers.toml`, `hosts.toml` | stay |
| Operator skills | `.claude/skills/almanac-lead`, `mill-lead` | stay |
| Runbooks, ADRs | `docs/` | stay |

## Elsewhere

| Piece | Where | Fate |
|---|---|---|
| almanac, skift, mill, thicket engines | steading-ai | reference, by pinned version |
| skift definition: compose, image pins, snapshot, rotation and runbooks | picklehome `homelab/services/skift` | **move** |
| skift's host side: deploy recipe, `op run` unit, secrets template, tailnet policy, backup | picklehome | reference |
| Bugsink | picklehome | reference, a shared service |
| Woodpecker (the CI gate for private repos) | picklehome | reference |
| host-state collector for picklelab | picklehome. `collect` is a copy of `checks/collect` here | reference |
| SSH export almanac's puller reads | pickleclaw `scripts/openclaw-ro` | reference |
| Case records from almanac-work | `docs/almanac/cases` in target repos | reference |
| skift CLI pin, rules, plugin, MCP registration, skill links | dotfiles | reference. Per-machine agent config |
| General agent rules (merging, worktrees, CI) | dotfiles | out. They apply to all work |
| Per-repo CI and Renovate | each repo | out. brinestead lists which repos it covers, in `tiers.toml` |
| Taskwarrior hooks, sync server, plugins, import scripts | dotfiles, picklehome, pickled-claude-plugins | out. Old backlog, to retire separately |
| coi sandbox, devhost scripts | pickled-coi, picklehome | out until one of them runs a worker |
| brineworks tasks, openclaw, second-brain jobs | several | out. None feeds the backlog |

Version drift seen while looking: the Mac's skift CLI is pinned at 0.5.3 and the server runs 0.5.4.
