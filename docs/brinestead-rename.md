# Renaming brined-almanac to brinestead

Status: stage 1 done 2026-12-23 (repository, checkout, LaunchAgent, project memory, skift URL, this repository's references). References in other repositories follow separately. Until dotfiles points at the new path, `~/github.com/technicalpickles/brined-almanac` is a symlink to `brinestead`; remove it after that. Stage 2 has not been started.

The rename is two separate jobs. **Stage 1** renames what people read: the GitHub repository, the checkout and the docs. **Stage 2** renames identifiers that prod uses to find its own state. Stage 1 is the whole rename as far as the project's name goes. Stage 2 is optional, and each row of it stands alone.

## The rule

The new name never reaches a running system by find-and-replace. An identifier that points at state stays `brined-almanac` until a step below moves the state with it.

## What holds state

Checked against the Mac on 2026-12-23 unless marked otherwise.

| Identifier | What hangs on it | If it changes with no migration | Stage 1 |
|---|---|---|---|
| `almanac::main("brined-almanac", …)` in `src/main.rs`, `Name:` in `cmd/brined-almanac/main.go` | The `almanac` column of the store. Live rows: 435 `seen`, 294 `ledger`, 294 `outbox`. Upstream also scopes `pending`, `runs`, `cursors` and `tripped` this way | The daemon sees an empty history and runs everything again | keep |
| `name: brined-almanac-prod` in `compose.prod.yaml` | Volumes `…_pgdata`, `…_taskchampion`, `…_bugsink`, `…_episodes` | New empty volumes. Refiles issues, resends Bugsink history, files each open outage again | keep |
| skift project `brined-almanac` (and `brined-almanac.upstream`) | 133 nodes ever numbered. Node references such as `brined-almanac#116` in docs and commits. `hosts.toml` sends the Mac's findings there | skift has no way to change a slug. A new project has none of the `almanac-key:` labels, so open findings file again | keep |
| `name = "technicalpickles/brined-almanac"` in `tiers.toml` | security-alerts picks its target from the repository | Must follow the GitHub name. Open alerts on this repository may file once more in a new project (inferred, not tested) | change |
| `~/.local/share/brined-almanac` | `prod.env`, `tiers.toml`, `known_hosts`, `transcripts/`, `host-state/`, `backups/`, `deadman.url` | `deploy` refuses, and the backups are left behind | keep |
| `~/.local/state/brined-almanac` | Deploy logs, farmhand logs | History splits | keep |
| Images `brined-almanac`, `brined-almanac-puller` | `:prod` and the SHA tags that `deploy --rollback` looks up | No rollback to a build from before the change | keep |
| `BRINED_ALMANAC_*` variables | `BRINED_ALMANAC_OP_TOKEN` is also a secret's name in Automic Vault | `deploy` and `cutover` can't get the token | keep |
| 1Password vault `brined-almanac` | Every line of `prod.secrets.env` | `op run` fails | keep |
| LaunchAgent `com.technicalpickles.brined-almanac.host-state` (loaded). Also `…mill-start` and `…farmhand.*` in the installers | The Mac's host-state report and its dead-man check | Installing a new label without removing the old one runs two collectors | keep |
| `/var/lib/brined-almanac/*` in the containers | Volume mount points | Safe only if `compose.prod.yaml` and the defaults in both binaries change together | keep |

Unaffected by either stage: the `almanac` label, the `almanac-key:` labels and the `<!-- almanac:… -->` issue markers. None contains the repository name.

## Stage 1: the repository and checkout

Paths that assume the old name break here, even with every runtime identifier kept.

1. Wait until no session or worktree is using the checkout. Worktrees store absolute paths.
2. Rename the repository on GitHub. Old clone and web URLs redirect until another repository takes the old name, so never create a new `brined-almanac`.
3. Move the checkout to `~/github.com/technicalpickles/brinestead`, then run `git worktree repair`.
4. In dotfiles, change the two skill paths in `claudeconfig.sh` and the `mill-mcp` path in `claude/mcp-servers.jsonc`, then run `./claudeconfig.sh`. The skill links and the `mill-trial` MCP server point into the old path and would fail quietly.
5. Reinstall the host-state LaunchAgent with `scripts/install-host-state`, under its existing label. Its plist runs `checks/collect` by absolute path, so the move stops the Mac's reports and its dead-man check until this is done.
6. Move `~/.claude/projects/-Users-technicalpickles-github-com-technicalpickles-brined-almanac` to the new path's name, or project memory starts empty.
7. Change `tiers.toml`, `README.md`, `CLAUDE.md`, the docs, and `repo_url` in `scripts/runner-vm-bootstrap` and `scripts/mill-vm-bootstrap`. Update the private `tiers.toml` in 1Password if it names the repository.
8. Set the new URL with `skift project update brined-almanac --vcs-url …`.
9. Change references in other repositories (list below).

**The VMs.** almanac-runner clones to `~/brined-almanac` and mill-runner to `/opt/brined-almanac`. Those are directory names, not repository names, and the redirect keeps `git pull` working. Leave them. farmhand pulls `main` on every tick, so a merge here is a deploy to that VM.

### Verify stage 1

- `mise run deploy` comes up healthy, and `docker volume ls` shows the same four volumes and no new ones.
- The row counts above have only grown.
- The next scan files nothing that was already filed.
- A farmhand tick on almanac-runner pulls and runs.
- Both skills load in a new session.

## Stage 2: runtime identifiers, only if the old name bothers you

Do one row per pull request. Take a `pg_dump` first and stop the stack while moving state.

- **Store scope.** Stop the daemon, confirm `pending` is empty, then update the `almanac` column from `brined-almanac` to `brinestead` in all seven tables in one transaction, including the `.dry-run` rows. Deploy the new name in the same window. A rollback needs the reverse update.
- **Compose project.** Either declare the old volume names as `external` in `compose.prod.yaml`, or dump and restore into new volumes. `scripts/restore-drill` already rehearses the restore.
- **State directories.** Stop the stack, move, and leave a symlink at the old path for one release.
- **Secrets.** Add the new names in Automic Vault and 1Password before the code asks for them.
- **LaunchAgents.** `bootout` the old label before installing the new one.
- **skift project.** Leave it. Renaming needs a feature skift doesn't have.

The program name `brined-almanac` can also just stay. It is an accurate name for the almanac binary inside brinestead.

## References in other repositories

Found by a name search on 2026-12-23. VMs, picklelab itself and GitHub settings were not searched.

| Repository | What | When |
|---|---|---|
| dotfiles | `claudeconfig.sh`, `claude/mcp-servers.jsonc` | step 4, breaks without it |
| dotfiles | `scripts/test-orb-tidy.py` names the puller image | only if images are renamed |
| picklehome | `docs/runbooks/rotate-skift.md` runs `sync-check` in the prod stack | stage 1 |
| picklehome | `homelab/services/host-state/collect` is a copy of `checks/collect`, and its header names this repository | stage 1 |
| picklehome, brineworks, pickleclaw | prose in service READMEs, `.env.example` and case records | when convenient |
