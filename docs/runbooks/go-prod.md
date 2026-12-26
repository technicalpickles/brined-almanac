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
each would file what the other files, or before a [switch](#switch) has copied
Rust's state here. It reads `prod.env` and asks about the Rust container twice,
at the start and again just before `up`, so a change made while the image builds
counts.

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

`checks/stack-health` and the dead-man ping watch the stack that is meant to be
live. Until the switch that is the Rust one, so nothing alerts when a read-only
Go stack is down, but a Go almanac that files for real beside Rust is critical.
After it, they watch this one and Rust's puller.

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

While Go is live, the dump has to be from after the switch to it. An older one
doesn't hold what Rust filed, so starting on it would file all of that again. The
script refuses it, and lists the dumps that are new enough. The switch itself
leaves the first of them, `almanac-switch-<time>.sql`, since that day's own dump
is usually from before it.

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
the same build back. While Go isn't the live side, `start`, `restart` and
`unpause` refuse if the container there would file for real. A read-only one
starts as usual. Stopping keeps every volume. `down --volumes` deletes the
store.

## Switch

`scripts/switch` moves the filing from Rust to Go, and back. It stops both
almanacs, copies what the new side needs, compares the two, dumps the new side,
and starts it. Nothing files for the few minutes that takes.

The old side's `almanac` container is removed, so nothing can start it by hand
and have both file. Its log goes to `logs/` in its state dir, and its build to
`build-rust` or `build-go` in the Rust state dir, where the way back finds it.
Keep that image: with no container on it, a `docker image prune -a` takes it. If
it's gone, the switch back says so before it stops anything, and how to build it.

Which side is live is in `live-stack` in the Rust state dir: `rust`, `go`, or
`switching-to-` one of them, and then the time of the switch. No file means
`rust`. Only the script writes it, and both deploys, `scripts/restore`, `go:prod`
and `stack-health` read it.

One switch runs at a time, and no live deploy brings a stack up during it. The
second one refuses and names the process it would have to wait for. A killed
run's lock doesn't block the next one.

### To Go

1. Deploy both stacks on the builds you want, and rehearse on a dump of prod,
   [as below](#rehearse-it).
2. Add both lines to `$GO_STATE/prod.env`. The running container doesn't read
   them until the switch:

   ```sh
   ALMANAC_MODE=live
   ALMANAC_READ_ONLY=0
   ```

3. See what it would do. This changes nothing, and names anything that isn't
   ready:

   ```sh
   mise run switch -- --to go
   ```

4. Do it. The last step is a deploy, so Automic Vault may ask:

   ```sh
   mise run switch -- --to go --apply
   ```

5. Check it:

   ```sh
   mise run go:prod -- exec -T almanac brined-almanac check    # says live
   checks/stack-health                                         # STACK OK
   ```

### Back to Rust

```sh
mise run switch -- --to rust
mise run switch -- --to rust --apply
```

It carries back what Go filed, so Rust can close it and doesn't file it again.
Rust's `almanac` comes back on the build it had. The puller, which ran all along,
stays on the build it has now.

Then delete the two lines from `$GO_STATE/prod.env`, and `mise run deploy -- --go`
brings the read-only dry run back if you want it.

### When it stops partway

Run the same command again. It picks up the same switch, and ends as if nothing
had stopped it. Until it has said `step commit`, you can also call it off by
asking for the side that was live, for example `--to rust --apply` during a
switch to Go. That starts the old side again, on a store the switch never wrote
to.

While a switch is unfinished nothing files. `stack-health` allows that for 30
minutes and then goes critical.

If it says that the new side did not come up, the state is already there. Fix
what deploy complained about and run it again, or switch back. It's done once the
new `almanac` is healthy. One that crashes and restarts is started again.

### When it will not drain

The script waits up to five minutes for the live side to finish its events, runs
and filings, and refuses if some are left. It then starts that side again and
copies nothing.

- **skift is down or refuses.** Filings stay `pending`. Fix skift and run it
  again.
- **A workflow tripped.** Its events wait until the trip clears. Find it in the
  `tripped` table, and fix that first.
- **The live side can't start at all**, so it can't finish. Put a build that
  starts back with `deploy --rollback`, let it drain, then switch.

Don't delete the rows to get past this. They are findings that `seen` already
holds, so nothing would file them again. There is no option to skip the wait
either: a filing that skift accepted just before the daemon died looks the same
as one it never got.

### What does not cross

| | What happens to it |
| --- | --- |
| `pending` events, `running` runs, `pending` filings | The switch waits for them, or doesn't happen |
| `failed` filings | Stay behind, and nothing files them again by itself. The switch lists them in `left-behind.tsv`, unless their finding ran again later. File what still matters by hand |
| `would-apply` filings, and everything else under `brined-almanac.dry-run` | Stay behind. A dry run did them, so there is nothing to finish |
| Runs that failed on Go before they filed anything | The run crosses, but not that it failed, so Rust doesn't try it again. The switch lists them in `left-behind.tsv` as `run failed`, unless their finding ran again later |
| `ledger`, `tripped`, `run_subjects`, `run_log` | Stay behind. The hourly budget doesn't start over: both sides count it from `runs`, which crosses. Only the note that a workflow already tripped is lost, so a trip can be reported once more |
| The `taskchampion` volume | Stays behind. Both sides file into skift |

Go tries a finding again when its filing or its run failed. Rust doesn't, so
after a switch back `left-behind.tsv` is the only place those show.

### What it leaves

`switches/<time>-to-<side>/` in the Rust state dir holds a dump of both stores,
both sides' state files, the copied rows and `left-behind.tsv`. They hold issue
bodies and nothing deletes them, so remove the directory once the new side has
run well for a couple of weeks.

`backups/almanac-switch-<time>.sql` in the new side's state dir is the oldest
dump that side can be [restored](#restore) from. `backup` prunes it after 14
days, like its own.

A switch to Go also keeps the Go database that was there, as
`brined_almanac_go_before_<time>`:

```sh
mise run go:prod -- exec -T db psql -U brined_almanac_go -d postgres -c '\l'
mise run go:prod -- exec -T db dropdb -U brined_almanac_go brined_almanac_go_before_<time>
```

### While Go is live

- **A plain `mise run deploy` refuses.** Its store doesn't know what Go filed.
  `--db-only` still works.
- **Leave the Rust puller running.** Go reads what it writes, and
  `stack-health` still checks it. Rust's `db` and `backup` can stay up too.
- **A new puller build needs its own command**, because the deploy that usually
  brings it refuses. Build it, then recreate only that service:

  ```sh
  sha=$(git rev-parse --short HEAD)
  docker build -f puller/Containerfile -t "brined-almanac-puller:$sha" puller/
  docker tag "brined-almanac-puller:$sha" brined-almanac-puller:prod
  av inject +BRINED_ALMANAC_OP_TOKEN -- sh -c 'export OP_SERVICE_ACCOUNT_TOKEN=$BRINED_ALMANAC_OP_TOKEN BRINED_ALMANAC_TIERS_SHA256=unused; op run --env-file prod.secrets.env -- docker compose -f compose.prod.yaml -p brined-almanac-prod up -d --no-deps puller'
  ```

- **To pause Go's filing**, stop its `almanac`. Deleting the two lines and
  deploying makes it a dry run, and `stack-health` stays green on it, because
  its containers are healthy.

### Rehearse it

```sh
mise run switch:rehearse -- --kills
```

It builds throwaway copies of both stacks and a throwaway skift, switches both
ways, checks that each side closes what the other filed and that nothing is
filed twice, and restores each side after its switch. With `--kills` it also
kills the switch at and inside every step. Several can run at once. Run it after
you change `scripts/switch`, `scripts/deploy`, `scripts/restore` or either prod
compose file.

Before the real cutover, run it on prod's own rows. This reads the dump that
`backup` wrote last night. It doesn't touch the prod stack, and removes its copy
when it ends:

```sh
STATE=${BRINED_ALMANAC_STATE:-$HOME/.local/share/brined-almanac}
mise run switch:rehearse -- --dump "$STATE/backups/almanac-$(date -u +%F).sql"
```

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
