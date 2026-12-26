# The Go prod stack

How to deploy, check, back up, restore and stop the Go port beside the Rust
almanac. [prod-on-the-mac.md](prod-on-the-mac.md) covers the Rust stack, and
this page points there for anything the two share.

The stack is the compose project `brined-almanac-go-prod`, defined in
`compose.go.prod.yaml`, with three services: `db`, `almanac` and `backup`.

| | Rust | Go |
| --- | --- | --- |
| Deploy | `mise run deploy` | `mise run deploy -- --go` |
| State dir | `BRINED_ALMANAC_STATE`, or `~/.local/share/brined-almanac` | `BRINED_ALMANAC_GO_STATE`, or `~/.local/share/brined-almanac-go` |
| Database and role | `almanac` | `brined_almanac_go` |
| Image | `brined-almanac`, `brined-almanac-puller` | `brined-almanac-go` |
| Health | port 8788 on the Mac | 8790 inside the container, not published |
| Tasks | taskchampion or skift | skift only, since the image has no `task` |
| Starts as | live | a read-only dry run |

**The Rust stack's puller stays the only puller.** It writes `transcripts/` and
`host-state/` in the Rust state dir, and the Go stack mounts both read-only. So
the Go stack needs that puller running, even after Go takes over the filing.

The commands below assume bash or zsh, run from the repo root:

```sh
GO_STATE=${BRINED_ALMANAC_GO_STATE:-$HOME/.local/share/brined-almanac-go}
```

## Set it up once

It uses the same 1Password items and the same `BRINED_ALMANAC_OP_TOKEN` as the
Rust stack, so there is nothing to create there.

1. Make the state dir:

   ```sh
   mkdir -p "$GO_STATE/backups"
   ```

2. Write `$GO_STATE/prod.env` with one line, the same skift address the Rust
   `prod.env` has. Write it by hand; don't copy the Rust file.

   ```sh
   SKIFT_ADDRESS=https://skift.<tailnet>.ts.net
   ```

   `ALMANAC_SCAN_INTERVAL_MINUTES` is optional, and 15 by default. Deploy
   refuses `TASKCHAMPION_SYNC_URL`.

`go-prod.defaults.env` in the repo sets `ALMANAC_MODE=dry-run` and
`ALMANAC_READ_ONLY=1`, and `prod.env` is read after it. A copied
`ALMANAC_MODE=live` is not enough to go live. Deploy refuses an empty
`ALMANAC_READ_ONLY=`, and the daemon takes it for `1`.

The Go state dir and its `backups/` must not be the Rust stack's, not even
through a symlink. Deploy and restore refuse that.

## Deploy

```sh
mise run deploy -- --go
```

It takes the same steps as [a Rust deploy](prod-on-the-mac.md#every-deploy):
clean tree, state dir, `tiers.toml`, pending events, build, `up --wait`,
`/healthz`, `sync-check`, and only then the `brined-almanac-go:prod` tag. It
says which way it is about to run, `read-only dry run` or `LIVE`. It does not
run the host-state collector, the puller or the LaunchAgent install, which
belong to the Rust deploy.

It refuses to go live while the Rust `almanac` container is running, because
each would file what the other files. It reads `prod.env` and asks about the
Rust container twice, at the start and again just before `up`, so a change made
while the image builds counts.

As a read-only dry run it still scans GitHub, Bugsink and skift every 15
minutes, with the same tokens as the Rust one, so those APIs see twice the
reads. What it would have done lands in its own `outbox` table as
`would-apply`.

## Check on it

`mise run go:prod` hands a compose command to this stack. It fills in the
values compose insists on, and refuses `up`, `create`, `run`, `watch` and
`scale`, which would make a container holding those stand-ins. It also refuses
a compose flag before the command, since `-p` there could name the Rust stack.

```sh
mise run go:prod -- ps
mise run go:prod -- logs --tail 50 almanac
mise run go:prod -- exec -T almanac curl -fsS http://127.0.0.1:8790/healthz
mise run go:prod -- exec -T almanac brined-almanac check
mise run go:prod -- exec -T almanac brined-almanac sync-check
```

- `ps` shows all three services healthy.
- `check` prints `ok, 3 workflow(s), read-only dry-run` or `live`. It is the
  quickest way to see which one is running.
- What a dry run would have filed:

  ```sh
  mise run go:prod -- exec -T db psql -U brined_almanac_go -d brined_almanac_go -c "select status, count(*) from outbox group by 1"
  ```

After a crash, the daemon waits up to 15 seconds for the dead one's lease to
run out before it answers `/healthz`. `connection refused` in that window is
normal.

`checks/stack-health` and the dead-man ping watch the Rust stack only. Nothing
alerts when this one is down.

## When it breaks

```sh
mise run go:prod -- ps -a
mise run go:prod -- logs --tail 100 almanac
mise run go:prod -- logs --tail 50 db
```

- **`up --wait` failed.** The logs above say why. The logs of the containers it
  replaced are in `$GO_STATE/logs/`, one file per deploy, and what deploy itself
  printed is in `~/.local/state/brined-almanac/deploy/`. If the first deploy ever
  fails, fix it and run it again. A database that no daemon has migrated counts
  as no pending events.
- **`/healthz` failed.** Look for a database error in the almanac's log. For
  `connection refused` just after a crash, wait 15 seconds.
- **`sync-check` failed.** Check `SKIFT_ADDRESS` in `prod.env`, then run the
  `sync-check` command above.
- **It is healthy and files nothing.** `check` says whether it is a read-only
  dry run.
- **It has nothing from picklelab.** The Rust stack's puller fetches that. See
  [The puller is unhealthy](prod-on-the-mac.md#the-puller-is-unhealthy).

A failed deploy can leave the containers on the new build. Fix forward, or roll
back.

## Rollback

```sh
docker images brined-almanac-go
mise run deploy -- --go --rollback <older sha>
```

A failed deploy leaves `brined-almanac-go:prod` where it was, though the
containers may be on the new build, and prints this command with the SHA filled
in. [Rollback](prod-on-the-mac.md#rollback) covers pending events and
migrations, which work the same way here.

## Back up

`backup` writes `$GO_STATE/backups/almanac-<date>.sql` once a day and keeps 14
days, like [the Rust one](prod-on-the-mac.md#backups). To take one by hand
before a deploy that adds a migration:

```sh
set -o pipefail
mise run go:prod -- exec -T db pg_dump -U brined_almanac_go brined_almanac_go > "$GO_STATE/backups/.pinned.tmp" &&
  mv "$GO_STATE/backups/.pinned.tmp" "$GO_STATE/backups/pinned-pre-migration-$(date +%F).sql"
```

## Restore

Choose the dump as in [Restore a dump](prod-on-the-mac.md#restore-a-dump), then
add `--go`:

```sh
scripts/restore lost-volume --go --lost-at 2026-12-28T08:00:00 "$GO_STATE/backups/almanac-<date>.sql"
scripts/restore bad-migration --go --want-migration <n> --rollback <older sha> "$GO_STATE/backups/almanac-<date>.sql"
```

It refuses a dump of the Rust store, and the Rust restore refuses a dump of this
one, before either stops anything. It stops `almanac` and `backup`, never
starts them, and prints the command that does. Before it drops the database it
dumps it to `$GO_STATE/backups/before-restore-<time>.sql`, and a restore that
fails after that prints how to load it.

To find `--want-migration`, list the migrations of the upstream rev the older
build pins. `00002_retries.sql` is migration 2:

```sh
git show <older sha>:go.mod | grep 'ivy/almanac '
gh api 'repos/steading-ai/almanac/contents/store/postgres/migrations?ref=<rev>' --jq '.[].name'
```

`<rev>` is the last part of the version, after the final hyphen.

Rehearse both cases, and a build that will not start, on a throwaway project:

```sh
mise run restore:drill -- --go
```

It needs a clean tree and takes a few minutes. Run it after you change
`scripts/deploy`, `scripts/restore` or `compose.go.prod.yaml`.

## Stop

```sh
mise run go:prod -- stop almanac    # the daemon; its store stays up and backed up
mise run go:prod -- stop            # everything
```

A run under way gets 30 seconds to finish. `mise run go:prod -- start` brings
the same build back. Stopping keeps every volume. `down --volumes` deletes the
store.

## Go live

Don't do this on its own. It is the last step of
[the cutover](../go-port-parity-plan.md#cutover-onto-a-fresh-go-store), after
the Rust `almanac` is stopped and drained and the Go store is seeded. A Go
stack that goes live on an empty store files every current finding again.

1. Add both lines to `$GO_STATE/prod.env`:

   ```sh
   ALMANAC_MODE=live
   ALMANAC_READ_ONLY=0
   ```

2. Run `mise run deploy -- --go`. It prints `LIVE`, or refuses if only one of
   the two is set.

Afterwards:

- **Don't run a plain `mise run deploy`.** It starts the Rust `almanac` again,
  live, beside this one. Nothing stops it.
- **Leave the Rust puller running.** Stop only the Rust `almanac`.
- **Expect `stack-health` to go critical**, and the dead-man check to email,
  because it expects the Rust `almanac` to be running. It has to learn about
  this stack before the cutover, or be paused.

To go back to a dry run, delete both lines and deploy again. That stops the
writing. It does not make it safe to start the Rust one, whose store never
heard of what Go filed.

## Deploy to a throwaway project

As [the Rust one](prod-on-the-mac.md#deploy-to-a-throwaway-project), with
`--go` and three variables, set in a script:

| Variable | Value |
| --- | --- |
| `BRINED_ALMANAC_COMPOSE_PROJECT` | Its project name. Neither stack's prod name. |
| `BRINED_ALMANAC_COMPOSE_FILE` | `compose.go.throwaway.yaml` |
| `BRINED_ALMANAC_GO_STATE` | The absolute path of its state dir, outside both prod ones |

There is no port to pick, and deploy refuses one. The state dir needs
`prod.env`, `tiers.toml`, `transcripts/` and `host-state/`, all in the one
place. With only `SKIFT_ADDRESS=http://skift:8080` in `prod.env` it comes up as
a read-only dry run against the stand-in skift.
