# Prod on the Mac

How to set up, deploy, and operate the brined-almanac prod stack on the Mac.
The design and its reasons are in
`docs/design/2026-11-06-prod-on-the-mac-design.md`. The Go port has a stack of
its own, covered in [go-prod.md](go-prod.md). It reads what this stack's
`puller` writes.

The stack is the compose project `brined-almanac-prod`, defined in
`compose.prod.yaml`, with four services:

- `db` is Postgres.
- `almanac` is the daemon.
- `puller` copies transcripts from picklelab.
- `backup` dumps the store once a day.

State lives in `~/.local/share/brined-almanac/`. Set `BRINED_ALMANAC_STATE` to
move it. The commands below call that directory `$STATE`. They assume bash or zsh, run from the repo root:

```sh
STATE=${BRINED_ALMANAC_STATE:-$HOME/.local/share/brined-almanac}
```

## Logs

A deploy keeps two records, both mode 0600 and never pruned:

- Everything the deploy printed, in
  `~/.local/state/brined-almanac/deploy/<UTC time>.log` (`-throwaway.log` for a
  throwaway run). Each step that can block says `deploy: waiting on ...` first,
  so the last such line names what a stuck run is stuck on.
- What the containers had logged, in `$STATE/logs/<UTC time>-before-<tag>.log`,
  saved before `up` can replace them. The daemon logs `workflow scan finished`
  with `workflow` and `seconds` for each scan, and `scheduled scan finished`
  with `seconds` for the whole tick.

A log that cannot be written only warns. A deploy an agent runs needs to be
unsandboxed.

## Gotchas for hand-typed compose commands

`mise run deploy` and `mise run prod` handle both traps. Read this section
before you type a `docker compose` command yourself.

1. In a mise-activated shell, `COMPOSE_PROJECT_NAME` is set to the dev project
   name. A bare `docker compose -f compose.prod.yaml ...` then targets the wrong
   project. Put `env -u COMPOSE_PROJECT_NAME` in front.
2. `compose.prod.yaml` refuses to load unless eight values are set:
   `BRINED_ALMANAC_GITHUB_TOKEN`, `BRINED_ALMANAC_GITHUB_ALERTS_TOKEN`,
   `BRINED_ALMANAC_PULLER_KEY`, `BRINED_ALMANAC_TIERS_SHA256`,
   `BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID`,
   `BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET` and
   `BRINED_ALMANAC_BUGSINK_DSN` and `BRINED_ALMANAC_BUGSINK_API_TOKEN`. For any
   subcommand other than `up`, put all eight in front with the value `unused`:

   ```sh
   env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml ps
   ```

   Never do this with `up`: it creates containers that hold the unused
   values. `up` goes through `mise run deploy` only.

Every hand-typed `docker compose` command in this runbook carries that prefix.

## One-time setup

Do this once, before the first deploy. The seven steps in 1Password come first.

### 1Password

1. Create a vault named `brined-almanac`. Put nothing else in it.
2. Create an item `github-token` with a field `token`. The value is a
   fine-grained personal access token with these settings:
   - Repositories: `technicalpickles/brineworks` and
     `technicalpickles/pickleclaw`.
   - Issues: write.
   - Metadata: read.
3. Create an item `github-alerts-token` with a field `token`. The value is a
   fine-grained personal access token for the security-alerts scan, which only
   reads. Settings:
   - Repositories: all repositories, so adding a repository to a tiers file
     never needs a token edit.
   - Dependabot alerts: read.
   - Secret scanning alerts: read.
   - Administration: read.
   - Metadata: read.

   Check the permissions before saving it: `GH_TOKEN=<new token> gh api -i
   repos/technicalpickles/dotfiles/vulnerability-alerts` answers 204. If it
   answers 403, the Administration permission is missing. Then check
   `repos/technicalpickles/brinestead/secret-scanning/alerts`
   answers 200. Use a repository with secret scanning on: one with it off
   answers 404 before GitHub checks the token, so it passes without the
   permission. A 403 there means Secret scanning alerts is missing, which is
   easy to do by picking Code scanning alerts, the entry next to it. Without this token in
   `GITHUB_ALERTS_TOKEN` the scan prints a skip message and finds nothing, but
   compose refuses to start prod without it.
4. Create an SSH key item named `puller`, with a new ed25519 key. 1Password
   generates the key. Copy the public key for the `authorized_keys` step below.
5. Create a service account with read access to the `brined-almanac` vault and
   nothing else. Copy its token.
6. Create an item `taskchampion` with fields `client_id` and
   `encryption_secret`. Copy both values from picklehome's item
   `op://picklehome/TaskChampion Sync`. A `client_id` names a task history, not
   a device, so the container shares the Mac's history. The two items hold the
   same values. A rotation touches both, and rotating the encryption secret
   re-initialises every replica.
7. Create an item `bugsink` with a field `dsn`: the DSN of the
   `brent-tool-failures` project in Bugsink, from the project's settings page.
   The DSN's host is a tailnet name, so it stays in the vault and out of the
   repo. Every scan sends the transcripts' new failed tool calls there as
   events (see "Bugsink gets no events" below). Give the item a second field,
   `api_token`: an API token that can read issues and their events in that
   project, and comment on, resolve and mute them. The same scan reads the
   project's open issues back with it and files a GitHub issue for each one
   that nobody has resolved or muted (see "Bugsink issues do not file" below).
   It also resolves or mutes an issue whose almanac issue was closed (see
   "Closed issues do not resolve" below).

`prod.secrets.env` in the repo holds the `op://` references to these items.
The item and field names above must match it.

The vault also holds one document that is not a secret: `tiers.toml`, the
tier declarations for private repositories that nothing public names
(created 2026-11-08). Its working copy is the gitignored `local/tiers.toml`.
Every `mise run deploy` fetches it with `op document get` into
`$STATE/tiers.toml` (mode 600), and compose mounts that file read-only into the
almanac container, where `LOCAL_TIERS` points at it. The daemon refuses to start
if the file is missing or does not parse. Deploy also passes the file's SHA-256
to compose as an environment value, which is what makes a redeploy pick up a
vault edit. To change it, edit `local/tiers.toml`, then from the repository
root save it and redeploy:

```sh
op document edit tiers.toml local/tiers.toml --vault brined-almanac
mise run deploy
```

On a fresh checkout, restore the working copy first:

```sh
op document get tiers.toml --vault brined-almanac --output local/tiers.toml
```

### State directory

Create the directory:

```sh
mkdir -p "$STATE/transcripts" "$STATE/backups"
```

The service account token lives in Automic Vault, not on disk. Copy the token
from step 5 in 1Password, then save it. `av` prompts for the value, so it never
appears on a command line:

```sh
av save BRINED_ALMANAC_OP_TOKEN
```

`scripts/deploy`, `scripts/cutover`, `scripts/bugsink-dry-run` and
`scripts/live-interop` run themselves under `av inject +BRINED_ALMANAC_OP_TOKEN`,
so each use is approved on the phone or the Mac and works from an agent
session. For a hand-typed command, wrap it the way the commands below do.
Nothing reads `$STATE/op-token` any more; if an older setup left one there,
delete it.

Write `$STATE/prod.env`:

```sh
ALMANAC_MODE=live
PULL_HOST=picklelab
PULL_USER=technicalpickles
TASKCHAMPION_SYNC_URL=https://taskchampion.<tailnet>.ts.net
```

- `ALMANAC_MODE=live` is required. Without it, nothing files. `scripts/deploy`
  asks `docker compose config` what value the almanac gets and refuses to start
  unless it is exactly `live`, because any other value (`Live`, a typo) is a
  silent dry run. Compose parses this file, so `export`, quotes, comments and
  a later line win the same way they do in the container.
  `compose.prod.yaml` and `prod.secrets.env` do not set it. The check needs
  `jq`.
- `PULL_HOST` is the name the puller container uses for picklelab. If the
  container cannot resolve `picklelab`, set it to picklelab's tailnet address
  (`tailscale ip -4 picklelab` prints it). On the Mac the CLI may not be on
  `PATH`. It lives at `/Applications/Tailscale.app/Contents/MacOS/Tailscale`.
  The puller checks host keys strictly and `known_hosts` is keyed by hostname,
  so also run `ssh-keyscan <address> >> "$STATE/known_hosts"` after the
  "Record picklelab's host key" step below. Keep the
  address out of the repo.
- `TASKCHAMPION_SYNC_URL` is the taskchampion sync server. Put the real host
  in place of `<tailnet>`. It is not a secret, so it lives here and not in
  1Password. With it set, the almanac files tasks through its replica in the
  `taskchampion` volume.
- `SKIFT_ADDRESS` sends `task:` targets to skift instead: its `https://` URL,
  `http://` URL, or an absolute unix socket path. A bare hostname is refused at
  startup. A `task:<project>` finding becomes a node in the skift project
  `<project>`. Set it in place of `TASKCHAMPION_SYNC_URL`, not beside it: the
  almanac refuses to start with both. Switch in the order under "Switching
  tasks to skift".
- `ALMANAC_SCAN_INTERVAL_MINUTES` is optional. The default is 15.
- `PULL_INTERVAL_MINUTES` is optional. The default is 10.

Record picklelab's host key:

```sh
ssh-keyscan picklelab > "$STATE/known_hosts"
```

Check that the service account can read the private key:

```sh
av inject +BRINED_ALMANAC_OP_TOKEN -- sh -c 'OP_SERVICE_ACCOUNT_TOKEN=$BRINED_ALMANAC_OP_TOKEN exec "$@"' sh op read "op://brined-almanac/puller/private key?ssh-format=openssh" | head -1
```

The output is one line, the OpenSSH private key header. If you see more, or an
error, stop and fix the item or the service account first.

### The authorized_keys line on picklelab

picklehome does not manage `authorized_keys` on picklelab, so this is a hand
edit, but you do not write the line by hand. `scripts/fence-line` builds it
from the item's public key and checks it with `ssh-keygen` before printing.
A hand-assembled line once came out with the key type twice, because the
item's public key field already starts with `ssh-ed25519`, and sshd skipped
it without a word.

Every fenced key on every host goes through the same three steps. A new host,
such as the WordPress droplet, repeats them with its own item, command, and
host name.

1. Print the line on the Mac and append it to `~technicalpickles/.ssh/authorized_keys`
   on picklelab:

   ```sh
   scripts/fence-line --item puller --from "$(tailscale ip -4)" --command /opt/pickleclaw/scripts/openclaw-ro/openclaw-ro-pull --comment brined-almanac-puller
   ```

2. Check that the host holds exactly that line. This fails, with the reason,
   on a missing line, a duplicate, or any difference:

   ```sh
   ssh picklelab cat .ssh/authorized_keys | scripts/fence-line --check --item puller --from "$(tailscale ip -4)" --command /opt/pickleclaw/scripts/openclaw-ro/openclaw-ro-pull --comment brined-almanac-puller
   ```

3. Test the fence with the real key:

   ```sh
   scripts/fence-test --item puller technicalpickles@picklelab
   ```

What the line says:

- `command=` runs `openclaw-ro-pull`, which ships with pickleclaw through
  picklehome's deploy. It accepts only `sessions` and
  `transcript <key> --since <epoch-ms>`. Anything else exits 2.
- `restrict` turns off forwarding, pty, and X11.
- `from=` limits the key to the Mac's tailnet address. Get it with
  `tailscale ip -4` on the Mac (same `PATH` caveat as above). If a container's ssh
  does not arrive from that address, the puller is refused. Drop `from=` and
  keep the rest.

`fence-test` reads the key into a temporary file and deletes it. It asks for
no command, runs `id` (which must not print `uid=`), and opens a port forward
to the host. It passes the forward only when the server refuses the channel.
`ssh -L` opens a channel only when something connects, so the probe connects
to the local port itself. It exits nonzero on any FAIL.

`fence-test` passes `-F /dev/null` and `IdentityAgent=none`. Without them, an
`IdentityFile` or agent from your ssh config is offered after the fenced key,
so a refused key falls back to your own key and the check tests the wrong
thing (the symptom is `bash: sessions: command not found`).

For the puller, also run its own commands. `fence-test` is generic and does
not know them:

```sh
key=$(mktemp)
av inject +BRINED_ALMANAC_OP_TOKEN -- sh -c 'OP_SERVICE_ACCOUNT_TOKEN=$BRINED_ALMANAC_OP_TOKEN exec "$@"' sh op read "op://brined-almanac/puller/private key?ssh-format=openssh" > "$key"
ssh -n -F /dev/null -o IdentityAgent=none -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes technicalpickles@picklelab sessions | jq '.sessions | length'
ssh -n -F /dev/null -o IdentityAgent=none -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes technicalpickles@picklelab version; echo "exit $?"
rm -f "$key"
```

`sessions` prints a number. `version` prints nothing and exits 2. If `sessions`
is refused with a permission error, either `from=` does not match the Mac's
address or the `authorized_keys` line holds the wrong public key. Run
`fence-line --check` to tell which, then test once without `from=`.

## First deploy

The first deploy adopts the interim store from the main checkout's container,
`brined-almanac-d34bd55b-db-1`. The order matters. `run` applies migrations on
start, and a restore into a migrated database fails on existing tables.

1. Build the images and start only the database:

   ```sh
   mise run deploy --db-only
   ```

2. Make sure the interim database is running, then copy its store into prod's
   database. Both commands stop on the first error:

   ```sh
   docker start brined-almanac-d34bd55b-db-1
   set -o pipefail
   docker exec brined-almanac-d34bd55b-db-1 pg_dump -U almanac almanac | env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml exec -T db psql -v ON_ERROR_STOP=1 -U almanac almanac
   ```

   `docker start` does nothing if the container is already up. The dump carries
   `_sqlx_migrations`, so the almanac sees its migrations as applied on start.

   A failed dump or restore must not pass quietly. If either command exits
   non-zero, stop here and fix it.

3. Compare the two databases. Both pairs of counts must be equal:

   ```sh
   for q in 'select count(*) from seen' 'select count(*) from _sqlx_migrations'; do
     docker exec brined-almanac-d34bd55b-db-1 psql -U almanac almanac -Atc "$q"
     env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml exec -T db psql -U almanac almanac -Atc "$q"
   done
   ```

   The first two lines are `seen` (interim, then prod). The last two are
   `_sqlx_migrations`. If either pair differs, the deploy stops here. Do not run
   step 4. The restore is wrong, and the daemon would refile every issue.

4. Deploy the whole stack:

   ```sh
   mise run deploy
   ```

   The puller pulls every session from the start, so the deploy waits several
   minutes for its first pass. The daemon is live from the moment it starts,
   and its first scan is immediate. On a first deploy the transcripts are
   still empty then, but its next scan comes 15 minutes later. As soon as the
   deploy returns, stop the daemon:

   ```sh
   env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml stop almanac
   ```

   Then check the issue counts in both repos' `almanac` label. A scan during
   the deploy may already have filed.

5. Preview on a copy (below). The live `unchanged` will equal the restored
   live ids, and the new issues in the preview are what files. If the
   restore had silently failed, every issue would show as new. Do not go on
   until the numbers make sense.

6. Start the daemon. Its first scan files what the preview showed:

   ```sh
   env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml start almanac
   ```

   Then confirm with a live backfill:

   ```sh
   mise run prod -- backfill
   ```

   It reports 0 queued, and `unchanged` is every issue the scan found.
   Anything queued means the scan and the preview disagree. Stop the daemon
   again and find out why.

7. Confirm the connection:

   ```sh
   mise run prod -- check
   ```

   It prints `ok`.

After this, the main checkout's database is an ordinary dev store.

### Preview a backfill on a copy

Copy prod's database into a throwaway Postgres and run the backfill there with
no `GITHUB_TOKEN` and no TaskChampion settings. Without them the almanac uses a
tracker that only prints, so nothing can file, whatever the mode. The run does
get the read-only `GITHUB_ALERTS_TOKEN` and the private tiers file, so
security-alerts scans the same repositories prod does. The run does not get `SKIFT_ADDRESS`, so
security-alerts cannot see which nodes are open and its delivery ids carry no day: the preview
lists sets that prod holds back. A dry run against prod's own database
would be harmless to `seen`, since 416e8e6 keeps dry-run rows under their own
almanac name, but it spends prod's run budget, so use the copy.

```sh
docker network create ba-preview
docker run -d --name ba-preview-db --network ba-preview -e POSTGRES_USER=almanac -e POSTGRES_DB=almanac -e POSTGRES_HOST_AUTH_METHOD=trust postgres:17-alpine
until docker exec ba-preview-db pg_isready -U almanac -q; do sleep 1; done
(set -o pipefail; docker exec brined-almanac-prod-db-1 pg_dump -U almanac almanac | docker exec -i ba-preview-db psql -q -v ON_ERROR_STOP=1 -U almanac almanac)
av inject +BRINED_ALMANAC_OP_TOKEN -- sh -c 'OP_SERVICE_ACCOUNT_TOKEN=$BRINED_ALMANAC_OP_TOKEN exec "$@"' sh op run --env-file prod.secrets.env -- sh -c 'GITHUB_ALERTS_TOKEN=$BRINED_ALMANAC_GITHUB_ALERTS_TOKEN exec "$@"' sh docker run --rm --network ba-preview -e DATABASE_URL=postgres://almanac@ba-preview-db:5432/almanac -e BRENT_TRANSCRIPTS=/transcripts -v "$STATE/transcripts:/transcripts:ro" -e GITHUB_ALERTS_TOKEN -e LOCAL_TIERS=/etc/brined-almanac/tiers.toml -v "$STATE/tiers.toml:/etc/brined-almanac/tiers.toml:ro" brined-almanac:prod backfill > "$STATE/preview.out"
```

`op run` resolves every secret in `prod.secrets.env`, but the container gets
only the alerts token. `-e GITHUB_ALERTS_TOKEN` with no value passes it from the
environment, so it never appears on a command line. The
first deploy with security-alerts files its whole backlog: one task per
repository with overdue alerts, plus one coverage task. This preview is where
to look at that backlog before it files.

A dry run records ids under the almanac name `brined-almanac.dry-run`, apart
from the live rows, so its own summary reports every issue as queued. The
live answer is the difference:

```sh
docker exec ba-preview-db psql -U almanac almanac -Atc "select delivery_id from seen where almanac = 'brined-almanac.dry-run' and delivery_id not in (select delivery_id from seen where almanac = 'brined-almanac') order by 1"
```

Not every new issue files. The `WouldApply` lines in `$STATE/preview.out` are what
files; the ones whose title names a new issue file on the live run. Then
clean up:

```sh
docker rm -f ba-preview-db && docker network rm ba-preview && rm "$STATE/preview.out"
```

## Every deploy

1. Commit your change. `mise run deploy` refuses a dirty tree and warns when
   the branch is not `main`.
2. Run:

   ```sh
   mise run deploy
   ```

`scripts/deploy` finds the repo from its own path, so it runs from any directory.

The task checks that `$STATE` has `prod.env`,
`known_hosts`, and `transcripts/`, then fetches `tiers.toml` from the vault.
It refuses while prod's `pending` table holds events: a binary with a different payload shape fails them, and their
delivery ids stay seen, so they never run
([steading-ai/almanac#10](https://github.com/steading-ai/almanac/issues/10)). Let them run on
the current binary first, or pass `--allow-pending` when you know the payload
shape did not change. It also refuses an empty store once a `prod` image
exists, because the store was lost: restore a dump first. It then builds both images under the short commit SHA
only, runs `docker compose up -d --wait` under one `op run` with the stack on
that SHA, checks `/healthz`, and runs `brined-almanac sync-check` in the
almanac container. Only after all three pass does it move the `prod` tag of
each image to the new build, so a build that fails to come up or cannot file
tasks leaves `prod` on the last good one. With
taskchampion, that pulls the server's whole history into a throwaway replica,
so a wrong sync URL, client id or encryption secret fails the deploy instead
of the first filing. It writes nothing to the server. An empty history also
fails, because nothing was decrypted. With skift, it reads one page of nodes,
so a wrong address, or a container whose traffic doesn't reach skift as the
Mac's tailnet node, fails the deploy the same way. The stack stays up on the
new build when it fails. Each of these failures prints the
`scripts/deploy --rollback <sha>` that returns to the build `prod` points at.
Last, the task prints `ps`.

To run a verb against prod's store with prod's token:

```sh
mise run prod -- check
mise run prod -- backfill
```

The `--` hands the verb and its arguments to `brined-almanac` in the running
`almanac` container. Argument pass-through is not yet confirmed. If a flag does
not arrive, run the `exec` by hand with `env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml exec almanac brined-almanac <verb>`.

To change `prod.env`, edit it and run `mise run deploy`.

## Switching tasks to skift

The taskwarrior import (`bin/skift-import-taskwarrior` in dotfiles) reads the
Mac's `task export` once. Anything the almanac files to taskwarrior after that
export is marked delivered in the almanac's store and never reaches skift, and
rerunning the import duplicates whole projects. So stop filing first:

1. Stop the almanac container (`docker compose -f compose.prod.yaml stop
   almanac` with the usual prefix). The puller can keep running.
2. `task sync` on the Mac, so the export has everything the almanac filed.
3. Run the import with `--apply`.
4. In `prod.env`, replace `TASKCHAMPION_SYNC_URL` with `SKIFT_ADDRESS`.
5. `mise run deploy`. Its `sync-check` reads from skift as the container sees
   it, so a reachability or identity problem stops here.
6. Watch the first scan. Tasks the import brought across carry their
   `almanac-key:` labels, so it should file nothing new.

Switched on 2026-12-10 at 01:44 UTC. No tasks were created or changed in
taskwarrior between the import and the switch, so the catch-up import sent
nothing. The first scan reported `found 37, queued 0, unchanged 37`.

Skift dedupes and resolves within one project, where taskwarrior matched a
key in any project. A task moved to another project by hand before the import
lands under its new project, so a host-state recovery won't close it and a
retry would file it again in the old one. Check `task almanac_key.any: export`
for moved tasks before step 3.

The import was applied on 2026-12-10 at 00:41:50 UTC, ahead of the switch,
with the almanac still filing to taskwarrior. So at switch time, replace step 3
with an import of only the tasks created since then:

```sh
task sync
task entry.after:2026-12-10T00:41:50Z export > /tmp/since-import.json
bin/skift-import-taskwarrior --input /tmp/since-import.json --apply --address <skift URL>
```

That sends only the new nodes for each project they touch. The importer has
not been run against a project that already exists yet, so check one project
afterwards: its old nodes should not be duplicated.

## Rollback

Every deploy tags the images with the commit SHA, so an older build is already
on the Mac. Find the SHA with `docker images brined-almanac`, then run:

```sh
mise run deploy -- --rollback <older sha>
```

It checks `prod.env` as a deploy does, refuses if either image for that SHA is
missing, recreates the containers on it, checks `/healthz`, runs
`sync-check`, and then points the `prod` tags at it. It builds nothing.

A rollback swaps the binary as a deploy does, so it runs the same
pending-event check and refuses while prod's `pending` table holds events
([steading-ai/almanac#10](https://github.com/steading-ai/almanac/issues/10)).
Pass `--allow-pending` when you know the older binary reads those events, for
example after [Restore a dump](#restore-a-dump):

```sh
mise run deploy -- --rollback <older sha> --allow-pending
```

A rollback to a build that predates `sync-check` fails at that step and
leaves `prod` alone, with the containers on the older build.

A rollback to a build from before the host-state episodes file (`ba8d26f` or
earlier) comes up as usual: compose still mounts the `episodes` volume, and
the older build ignores it. It does not update the file either. Before you
deploy forward again after a rollback that ran for over an hour, remove the
file, with the prefix from
[the gotchas](#gotchas-for-hand-typed-compose-commands):

```sh
docker compose -f compose.prod.yaml exec almanac rm -f /var/lib/brined-almanac/host-state/episodes.json
```

Kept, the file can still hold a missing-report outage that the older build
saw recover and close. If that host's report is missing again when the newer
build starts, it takes the new outage for the closed one and files nothing.
Removed, the newer build starts empty, and the worst case is one more task for
an outage still open.

A deploy whose new build fails `up --wait`, `/healthz` or `sync-check` leaves
the `prod` tags on the earlier build, but the containers may already be
running the new one. The failure prints the rollback command with the SHA
that `prod` points at. Fix forward, or run it.

Migrations are forward-only. If the newer build ran a migration that the older
build does not know, the rollback fails or misbehaves. In that case, restore a
dump taken before the migration with [Restore a dump](#restore-a-dump).
`scripts/restore` prints this rollback as the next command, only after the
restored store passes every check.

Never start the daemon on an empty store while issues or tasks filed by the
old one exist, and never start it on a restored store unless
[`scripts/restore`](#restore-a-dump) reported `restore: ok`. A fresh store starts
its run ids again at `run-1`, and a restored one starts again where the dump
left off. Either way the trackers already hold some of those keys, so a new
finding that gets one files nothing.

Do not run plain `mise run deploy` (without `--rollback`) to roll back. It rebuilds from the current commit
and moves `prod` back.

## Deploy to a throwaway project

`scripts/deploy` can run against a compose project that is not prod, for a
restore drill. It builds real images and starts the real stack, live, but
calls neither `av` nor `op`. Set the variables in a script, not on the command
line:

| Variable                         | Value for a throwaway run                                             |
| -------------------------------- | --------------------------------------------------------------------- |
| `BRINED_ALMANAC_COMPOSE_PROJECT` | Its project name. Not `brined-almanac-prod`.                          |
| `BRINED_ALMANAC_COMPOSE_FILE`    | `compose.throwaway.yaml`, or another compose file. Not prod's.        |
| `BRINED_ALMANAC_PORT`            | A free loopback port. Not 8788.                                       |
| `BRINED_ALMANAC_STATE`           | The absolute path of its state dir. Not prod's, and not inside prod's |

If any of the first three is set, even to an empty value, the run is a
throwaway, and deploy refuses unless all four are set and none is prod's.
`scripts/restore` reads the same project, file and state dir. It refuses one of
the first two without the other, and either prod stack's project or file.

The state dir needs `prod.env`, `known_hosts`, `transcripts/` and
`tiers.toml`. Write them new, because deploy refuses a symlink there. Set `ALMANAC_MODE=live` and `SKIFT_ADDRESS=http://skift:8080` in
`prod.env`. `compose.throwaway.yaml` runs a stand-in skift at that address.

Before it builds, deploy reads the config that compose would start. It refuses
a port, a bind mount, a volume or a network that is not the project's own. It
also refuses a `SKIFT_ADDRESS` or `TASKCHAMPION_SYNC_URL` whose host is not a
service in the compose file, because a live daemon files there.

A throwaway run differs from a prod deploy in these ways:

- The secrets are placeholders.
- The images are tagged `<project>-<sha>`. `--tag` must start with
  `<project>-`, so a build never replaces a prod build's image.
- No `prod` tag moves. `--rollback` still works, with any tag on the Mac.
- It skips `checks/collect` and the LaunchAgent install.

The check compares against `~/.local/share/brined-almanac` and
`~/.local/share/brined-almanac-go`. If either prod's state dir ever moves,
change that list in `scripts/deploy` too.

## Rotation

- **GitHub token.** Edit the `token` field of `github-token` in
  1Password. Run `mise run deploy`.
- **GitHub alerts token.** Edit the `token` field of `github-alerts-token` in
  1Password, then check it as in the setup step. Run `mise run deploy`.
- **Puller key.** Regenerate the SSH key in the `puller` item. Replace the
  `authorized_keys` line on picklelab: print the new one with
  `scripts/fence-line`, replace the old one, and confirm with
  `scripts/fence-line --check` (both as in "The authorized_keys line on
  picklelab"). Run `mise run deploy`.
- **Service account token.** Create a new token in 1Password, then overwrite
  the Automic Vault entry:

  ```sh
  av save BRINED_ALMANAC_OP_TOKEN
  ```

  Copy the new token from 1Password first.

  The next `mise run deploy` uses it.
- **Bugsink DSN.** Create a new DSN on the `brent-tool-failures` project in
  Bugsink, put it in the `bugsink` item's `dsn` field, and run
  `mise run deploy`. Delete the old DSN in Bugsink after the next scan sends.
- **Bugsink API token.** Create a new token in Bugsink, put it in the
  `bugsink` item's `api_token` field, and run `mise run deploy`. Delete the old
  token in Bugsink after the next scan reads.
- **Taskchampion `client_id` or `encryption_secret`.** The same two values live
  in the `taskchampion` item here and in picklehome's `TaskChampion Sync`
  item, and the Mac's `taskrc` reads the picklehome one. Change both items to
  the same new value, then run `mise run deploy`. Its `sync-check` step proves
  the container can read the history. Rotating the `encryption_secret`
  re-initialises every replica, including the Mac's, because the history on
  the server is encrypted with the old secret.

The containers hold the secrets in their environment as created. A rotated
value reaches them only when `mise run deploy` recreates them.

## When it breaks

Start with the stack's state and the health endpoint:

```sh
env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml ps
curl -f http://127.0.0.1:8788/healthz
```

Read the logs. The almanac logs JSON lines.

```sh
env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml logs -f almanac
env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml logs -f puller
```

### The puller is unhealthy

The healthcheck fails when `$STATE/transcripts/.last-pull` is older than three
times `PULL_INTERVAL_MINUTES`. That means one of three things:

- picklelab is unreachable. If the log shows a name-resolution error, set
  `PULL_HOST` in `prod.env` to picklelab's tailnet address (`tailscale ip -4
  picklelab`), run `ssh-keyscan <address> >> "$STATE/known_hosts"`, and run
  `mise run deploy`. Without the `known_hosts` entry, the strict host-key check
  fails.
- The forced command refused the request. The log shows the one-line reason
  from `openclaw-ro-pull`. Check that picklelab has the current pickleclaw
  deploy.
- picklelab rejected the key or the source address. Run
  `ssh picklelab cat .ssh/authorized_keys | scripts/fence-line --check ...`
  with the puller's flags (see "The authorized_keys line on picklelab"). It
  says whether the line is missing, duplicated, or differs from the `puller`
  item. If the line is right, drop `from=` to test.

`docker compose logs puller` (with the prefix) shows which.

### The almanac is unhealthy or files nothing

- Look for `scheduled scan finished` in the almanac log. The daemon writes one
  every 15 minutes, with `found`, `queued` and `unchanged` counts, so a quiet
  log means the daemon is not scanning, not that nothing is new.
- Run `mise run prod -- check`. A failure here points at the database or the
  GitHub token.
- If nothing files, check that `prod.env` has `ALMANAC_MODE=live`.
- Run `mise run prod -- sync-check` to test the tasks side alone. With
  `SKIFT_ADDRESS` set it prints `skift ok, listed nodes` or says why the
  listing failed. With taskchampion it prints `sync ok, pulled N task(s)` or
  `Failed to synchronize with server`.
  The failure does not say why. A wrong `client_id`, a wrong
  `encryption_secret` and an unreachable host all read the same, so compare
  the container's values against the Mac's (hash them, never print them) and
  `curl` the `TASKCHAMPION_SYNC_URL` host from inside the container.
- To prove the other direction, that the Mac can read what the almanac
  writes, run `scripts/live-interop` from a checkout. It files one probe task
  into the live history. Run `task sync` on the Mac, find it with
  `task +almanac "description.has:interop" list`, then delete it. Used once on
  2026-11-08: the Mac read the task with `almanac_key` and its annotation
  intact.
- If `up --wait` fails, read the almanac container's logs
  (`docker compose -f compose.prod.yaml logs almanac` with the usual prefix).
  A half `TASKCHAMPION_*` configuration panics at startup for every verb, so
  the daemon crash-loops and `mise run prod -- check` cannot run. A missing
  variable named there means `prod.env` or the `taskchampion` item in
  1Password is incomplete. A missing `TASKCHAMPION_SYNC_URL` with the secrets
  present fails the same way. `scripts/deploy` refuses a `prod.env` that gives
  the almanac neither `TASKCHAMPION_SYNC_URL` nor `SKIFT_ADDRESS` (as compose
  reads the file) before building.
- If `mise run deploy` fails on a `:?` message, you ran `up` by hand. Use
  `mise run deploy`.

### Bugsink gets no events

Each scan prints one `transcript-shipper:` line to the daemon's log:

```sh
env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml logs almanac | grep transcript-shipper
```

- `sent N of M event(s)` is a healthy scan. The first scan after a deploy
  sends all history; later scans send the last hour again plus anything new,
  and Bugsink stores a repeated event once.
- `Bugsink unreachable` means the container cannot reach the DSN's host.
  The host is a tailnet name, so check the Mac's Tailscale first.
- `Bugsink answered 403` or `401` means the DSN is wrong or was deleted in
  Bugsink. Rotate it as in "Rotation".
- A failure stops that scan's send and keeps the cursor at the last event
  Bugsink accepted, so the next scan picks up where it stopped. It never
  fails the scan.

The cursor is a file in the `bugsink` volume. Removing the volume resends all
history on the next scan, which costs traffic and nothing else.

### Bugsink issues do not file

Each scan prints a `bugsink-issues:` line when it skips:

- `BUGSINK_API_TOKEN or BUGSINK_DSN is not set, skipping` means the container
  has no token or no DSN. Check the `bugsink` item's `dsn` and `api_token`
  fields, then run `mise run deploy`.
- `skipping <issue>: no <name> tag` means a Bugsink issue the shipper did not
  create. Nothing files for it.

A read that Bugsink refuses fails the scan, and the scan's error names the
read and the status. A `401` or `403` means the token is wrong or was deleted.
An issue files once its event count reaches its class's threshold, so a quiet
issue stays unfiled until it grows. Muting an issue in Bugsink stops its
filing, and resolving it does too until it regresses.

### Closed issues do not resolve

Each scan reads the almanac issues in both repositories before it files, using
`GITHUB_TOKEN`. A Bugsink issue is acted on when its newest almanac issue is
closed and was filed for the issue's current regression count:

- Closed as completed: the scan comments on the Bugsink issue with a link to the
  close, then resolves it.
- Closed as not planned: the scan comments, then mutes it until 50 events arrive
  within a day. `MUTE_WAKE_EVENTS` in `src/resolve_on_close.rs` sets the 50.
  The scan does not mute it again after it wakes.
- Closed with no reason, or reopened: nothing changes.

The scan prints a `bugsink-issues:` line when it cannot:

- `GITHUB_TOKEN is not set, not resolving closed issues` means the container has
  no token. Check `BRINED_ALMANAC_GITHUB_TOKEN`, then run `mise run deploy`.
- `not resolving closed issues: GitHub ... answered <status>` means the read
  failed. Filing goes on, and the next scan tries again.
- `resolve <issue>: answered <status>`, or the same for `mute-until`, means
  Bugsink refused. A `401` or `403` means the token lacks the right to comment,
  resolve or mute. The next scan tries again.

A dry run prints `dry run, would resolve <issue> for <url>` and changes nothing.
`scripts/bugsink-dry-run` shows what the next live scan would do.

### Files in the state directory

The puller writes these under `$STATE/transcripts/`:

- `<safe-key>.jsonl`, one per session.
- `.cursors.json`, mode 600. Inside the container the puller's uid 10002 owns
  it; on the Mac, OrbStack shows it as your user. The daemon ignores dotfiles.
- `.last-pull`, the time the last completed pass ended.

The state directory must hold no private key and no GitHub token. To check:

```sh
grep -rl 'PRIVATE KEY' "$STATE"
grep -rl 'github_pat_' "$STATE"
```

Both print nothing.

## Host state

A LaunchAgent on the Mac runs `checks/collect` every 300 seconds. The collector
runs `puller-age` and `stack-health` and writes their results to
`$STATE/host-state/mac.json`. The almanac container mounts that directory
read-only at `/host-state` (`HOST_STATE_REPORTS`), and each scan files a task
into `brined-almanac` when a check has stayed critical or unknown for 10
minutes, or warning for 24 hours, or when the report is older than 30 minutes.
A rescan files nothing new.

An old report files only when this almanac process also scanned within the
last 20 minutes (`WAKE_GAP`). After the Mac sleeps, the first scan on waking
can beat launchd's next collector run, so that scan, and the first scan after
the almanac starts, file no old-report task; a report that is really old files
on the next scan. Raising `ALMANAC_SCAN_INTERVAL_MINUTES` above 20 minutes
stops old reports from ever filing. For the same reason a one-shot
`backfill --dry-run`, including `scripts/host-state-dry-run`, has no previous
scan and never shows a `no report from mac since ...` finding for an old
report. A missing or unreadable report files at once either way.

The scan keeps the outages it has seen in the `episodes` volume, at
`/var/lib/brined-almanac/host-state/episodes.json` (`HOST_STATE_EPISODES`),
and rewrites that file after every live scan. It is what keeps one outage on
one task across a restart, a redeploy, or the Mac sleeping through scans. A
dry run reads it and never writes it. Each scan first takes up a save by
another live run, so a live `mise run prod -- backfill` beside the daemon keeps
an outage on one task too. Two live host-state scans that overlap (milliseconds
apart) still both start from the same file: an outage that begins between
them can file under two minutes, and the later save keeps only its own. When the file is missing, unreadable or
garbled, the almanac logs `host-state: ... so this run remembers no outage`
once and starts empty. When it cannot write the file, it logs
`host-state: cannot save the episodes` on every scan. Either way every finding
still files. The cost is that an outage open at the time may file a second
task, and removing the volume costs the same. To read the file, with the
prefix from [the gotchas](#gotchas-for-hand-typed-compose-commands):

```sh
docker compose -f compose.prod.yaml exec almanac cat /var/lib/brined-almanac/host-state/episodes.json
```

- Report: `$STATE/host-state/mac.json`.
- Collector log: `$STATE/host-state.log`. It sits one level above
  `host-state/` because the scan logs every file in that directory that no
  declared host owns.
- Plist: `~/Library/LaunchAgents/com.technicalpickles.brined-almanac.host-state.plist`,
  rendered from `checks/launchd/` by `scripts/install-host-state`. It points at
  the main checkout, so the agent follows `main`.

`mise run deploy` creates `$STATE/host-state` before `up` (Docker would create
a missing bind source as a root-owned directory) and installs the agent once
the stack is healthy. Just before `up`, after the image builds, it also runs
the collector once, so a fresh report exists when the almanac's first scan runs; if that fails, the deploy
stops before `up`. It then runs the puller's `fetch-report.sh` once through compose, so
picklelab's report is in place for that scan too. That fetch never fails the deploy: if
`$STATE/host-state/picklelab.json` is still missing, the deploy warns that a
`no report from picklelab` task will be filed and goes on. If the install fails, the deploy says the stack is
running and exits 1. Fix the cause and run `scripts/install-host-state` again;
it unloads a loaded agent before loading, so it is safe to repeat.

Deploy from the main checkout, after the host-state work is merged: the deploy
refuses when `checks/collect` is missing. The agent runs whatever that
checkout's working tree holds, so leaving the checkout on a branch without
`checks/collect` stops the report, and a task files after 30 minutes.

To see what the installer would write, without changing anything:

```sh
scripts/install-host-state --print
```

Run one check by hand:

```sh
checks/puller-age
checks/stack-health
```

Each prints one status line. The exit code is 0 OK, 1 warning, 2 critical, 3
unknown.

`stack-health` checks the stack that is meant to be live. After
[a switch to Go](go-prod.md#switch) that is Go's three services and this
stack's puller, and it goes critical if this stack's `almanac` runs beside them.
While this stack is live, it goes critical if Go's runs live beside it. A
read-only one is fine.

Run the collector by hand:

```sh
checks/collect checks/hosts/mac.conf
jq . "$STATE/host-state/mac.json"
```

Read the agent's state:

```sh
launchctl print gui/$(id -u)/com.technicalpickles.brined-almanac.host-state
```

`state = not running` between runs is normal. Before the agent's first run
finishes, `last exit code = (never exited)`; after that, `last exit code = 0`
means the last run finished; `runs` counts them. A check that failed is not a failed run:
the collector exits 0 and records the status in the report. `stack-health`
status 3 with `docker not reachable` means `docker` fails under launchd, so
check the plist's `PATH` and `HOME`.

To unload the agent:

```sh
launchctl bootout gui/$(id -u)/com.technicalpickles.brined-almanac.host-state
rm ~/Library/LaunchAgents/com.technicalpickles.brined-almanac.host-state.plist
```

With the agent gone the report goes stale, and the next scan after 30 minutes
files `host-state: no report from mac since ...`. Unload the agent only when
you also mean to stop that.

### When the stack itself is down

Every alert above is filed by the almanac, which runs on the same OrbStack
Docker engine it reports on. OrbStack pauses that engine when the Mac sleeps
(`power.pause_in_sleep: true`) and resumes it only when the Mac wakes fully,
with the display on. In between, macOS spends most of its time in DarkWake: the
display is off, but background tasks and remote sessions still run. The Docker
API hangs during DarkWake while `orbctl status` still says Running. The
collector still runs and marks `stack-health` critical, but nothing files it.
Prod was paused this way for most of 2026-12-10 and 2026-12-11 with no alert
(brined-almanac#97).

So the collector also pings a dead-man check at healthchecks.io after every
run: the check's URL when `stack-health` is ok, and the URL plus `/fail` when
it is not. A `/fail` ping alerts at once. Missed pings alert after the grace
period, which also covers the Mac being asleep, offline or off, and the
LaunchAgent not running. healthchecks.io sends the alert by email.

Set it up once:

1. In healthchecks.io, create a check with period 5 minutes and grace 10
   minutes, and copy its ping URL.
2. Save it where the collector reads it, readable only by you:

   ```sh
   umask 077
   pbpaste > "$STATE/deadman.url"
   ```

3. Run the collector once by hand (below) and confirm the check shows a
   ping. Nothing else needs reloading: the collector reads `mac.conf` and the
   URL file on every run.

The URL is a secret, because anyone holding it can mark the check up or down,
so it lives in its own file and the collector never logs it. Without the file
the collector skips the ping and writes a `deadman:` line to
`$STATE/host-state.log`. A failed ping writes a line there too, and never
fails the run.

When the email arrives, check the engine first:

```sh
curl -s -m 10 --unix-socket ~/.orbstack/run/docker.sock http://localhost/_ping
```

If it answers `OK`, the engine is fine, so look at the containers. If it times
out, wake the Mac:

```sh
caffeinate -u -t 20
```

That command turns the display on, which resumes the engine without a restart.
Run the `_ping` check again, then check prod:

```sh
curl -s -m 10 http://127.0.0.1:8788/healthz
```

If both answer, a sleep pause was the cause. OrbStack's log has the times, in
local time. A last line of `msg=sleep` means that the engine is paused now:

```sh
grep -E 'msg=(sleep|wake)$' ~/.orbstack/log/vmgr.log | tail -4
```

The engine pauses again the next time the Mac sleeps. To keep the Mac awake
while you work, run `caffeinate -i` in another terminal after the Mac is fully
awake. It has no effect if you start it in DarkWake, and it doesn't stop the
sleep that closing the lid causes.

Restart OrbStack only if `_ping` still times out after the wake. First copy
`~/.orbstack/log/` aside as evidence for an upstream report. The restart stops
every container and machine on the engine, not only prod:

```sh
orbctl stop && orbctl start
```

Prod's containers come back on their own, and `/healthz` should answer within a
minute.

### picklelab's report

picklelab runs its own collector, which writes `/var/lib/host-state/picklelab.json`
(mode 0644) every 300 seconds. The puller fetches that file on each pass with
a second fenced key and writes it to `$STATE/host-state/picklelab.json`. The
Mac's collector keeps writing `mac.json` in the same directory. The puller
mounts it read-write, and the almanac container still mounts it read-only.

`fetch-report.sh` keeps the old file when the fetch fails and logs one
`fetch-report:` line. It reuses the puller's `known_hosts`, which already holds
picklelab, so strict host key checking needs nothing new.

Set it up once, in this order:

1. Create an SSH key item named `host-state-report` in the `brined-almanac`
   vault, with a new ed25519 key. 1Password generates the key. The item must
   exist before the deploy, because `op run` fails on a reference to a
   missing item. The reference is in `prod.secrets.env` as
   `BRINED_ALMANAC_REPORT_KEY`.
2. Add the fence line and check it, as in "The authorized_keys line on
   picklelab":

   ```sh
   scripts/fence-line --item host-state-report --from "$(tailscale ip -4)" --command 'cat /var/lib/host-state/picklelab.json' --comment brined-almanac-host-state
   ssh picklelab cat .ssh/authorized_keys | scripts/fence-line --check --item host-state-report --from "$(tailscale ip -4)" --command 'cat /var/lib/host-state/picklelab.json' --comment brined-almanac-host-state
   scripts/fence-test --item host-state-report technicalpickles@picklelab
   ```

   Append the first command's output to `authorized_keys` on picklelab before
   the second.

The forced command prints the report and does nothing else, whatever the
client asks to run. `restrict` and `from=` work as in the puller's line above.
The "no command" probe in `fence-test` prints the report.

`REPORT_KEY` is optional in `compose.prod.yaml`, so the `unused` placeholder
lists in `mise.toml`, this runbook, and `scripts/deploy` do not include it.
Without the key the puller logs `REPORT_KEY is empty, skipping`, the
transcript pass runs as usual, and the next scan files `picklelab/stale/<UTC minute>`.

What a stale picklelab means. The same finding, `no report from picklelab
since ...`, covers four causes. Check them in this order:

1. `docker logs brined-almanac-prod-puller-1 | grep fetch-report` names the
   failure: `ssh failed` (the fence, the key, or picklelab down), `not json`,
   or `not a report for picklelab`.
2. `ssh failed` with a report that exists on picklelab means the fence line or
   `from=` is wrong. Run `fence-line --check` and `fence-test` as above.
3. The report on picklelab is old when picklelab's collector timer stopped. The
   fetch succeeds and the file's `generated_at` stays old, so the finding names
   that age. If the report is missing on picklelab, the fence's `cat` exits 1 and
   the log says `ssh failed`, as in cause 1.
4. The puller is down. Its healthcheck says so first.

## Backups

Losing the `pgdata` volume refiles every issue. A restore from a dump also
skips new findings, and nothing logs an error. Almanac keys each effect
`run-<n>:<i>`, and `<n>` comes from the `run_seq` sequence. A dump holds
`run_seq` at its value when the dump ran, so after a restore almanac hands out
again the run ids it issued between the dump and the loss. Each tracker treats
a key it already holds as a retry. The GitHub tracker finds the
`<!-- almanac:<key> -->` marker on the old issue, the skift tracker finds the
`almanac-key:` label on the old node, and the taskwarrior tracker finds the
`almanac_key` attribute on the old task. A new finding that gets a reused key
then files nothing. [Restore a dump](#restore-a-dump) moves `run_seq` past
every reused id. The root fix is upstream, in
[steading-ai/almanac#34](https://github.com/steading-ai/almanac/issues/34),
and #43 tracks it here.

The `backup` service wakes every minute and writes
`$STATE/backups/almanac-<date>.sql` (UTC date) when none exists for today, so
once a day, shortly after UTC midnight, or within a minute of waking when the
Mac slept through it. A restart finds today's dump and leaves it. It deletes
dumps older than 14 days. Its healthcheck fails when no dump is
younger than 25 hours. The dumps hold event payloads, which carry transcript
text, so they stay in the state directory, outside the repo, like the
transcripts themselves.

To take a dump by hand, before a deploy that adds a migration:

```sh
STATE=${BRINED_ALMANAC_STATE:-$HOME/.local/share/brined-almanac}
env -u COMPOSE_PROJECT_NAME BRINED_ALMANAC_GITHUB_TOKEN=unused BRINED_ALMANAC_GITHUB_ALERTS_TOKEN=unused BRINED_ALMANAC_PULLER_KEY=unused BRINED_ALMANAC_TIERS_SHA256=unused BRINED_ALMANAC_TASKCHAMPION_CLIENT_ID=unused BRINED_ALMANAC_TASKCHAMPION_ENCRYPTION_SECRET=unused BRINED_ALMANAC_BUGSINK_DSN=unused BRINED_ALMANAC_BUGSINK_API_TOKEN=unused docker compose -f compose.prod.yaml exec -T db pg_dump -U almanac almanac > "$STATE/backups/.pinned.tmp" &&
  mv "$STATE/backups/.pinned.tmp" "$STATE/backups/pinned-pre-migration-$(date +%F).sql"
```

The dump lands under a temporary name first, so a `pg_dump` that fails part
way never leaves a short file under the `pinned-` name. The `pinned-` name keeps it out of the 14-day prune, and `backup` never
writes over it. Delete it by hand once the migration has proved good.

The backups live on the same disk as the volume. They cover a lost volume or a
bad migration, not a lost Mac.

### Restore a dump

`scripts/restore` covers both cases above: a lost `pgdata` volume and a bad
migration. It checks the dump before it touches anything, stops `almanac` and
`backup` itself, replaces the database, moves `run_seq`, and checks the
restored store. It never starts a container. Each failed check ends the run
with exit 1 and a line that says what to do next.

#### Choose the dump

- **Lost volume.** Take the newest `almanac-<date>.sql` in
  `$STATE/backups/` that was written before the loss. The `backup` service
  dumps whatever store it finds, so a dump written after the loss can hold
  the store almanac rebuilt on the new volume.
- **Bad migration.** Take `pinned-pre-migration-<date>.sql` if you took one,
  else the newest `almanac-<date>.sql` written before the bad deploy. A dump
  written after it holds the migrated store.

After [a switch back from Go](go-prod.md#switch), neither case can use a dump
from before it: that one doesn't hold what Go filed, so all of it would be filed
again. The switch leaves `almanac-switch-<time>.sql` as the first good one.

Go by the time each file was written, which `ls -l "$STATE/backups"` shows in
local time. The date in an `almanac-<date>.sql` name is in UTC. A dump written
on the evening of December 11 in New York is `almanac-2026-12-12.sql`.

#### Run it

Run it with `STATE` set to the state directory the stack deploys with
(`${BRINED_ALMANAC_STATE:-$HOME/.local/share/brined-almanac}`):

```sh
# Lost volume. --lost-at is when the volume was lost, in local time, or UTC with a trailing Z.
scripts/restore lost-volume --lost-at 2026-12-09T08:00:00 "$STATE/backups/almanac-<date>.sql"

# Bad migration. --rollback is the build from before it; --want-migration is the newest migration that build knows.
scripts/restore bad-migration --want-migration <n> --rollback <older sha> "$STATE/backups/almanac-<date>.sql"
```

To find `--want-migration`, read the upstream almanac rev that the older
build pins, then list that rev's migrations. `0005_ledger.sql` is
migration 5:

```sh
git show <older sha>:Cargo.lock | grep -A2 '^name = "almanac"'
gh api 'repos/steading-ai/almanac/contents/crates/almanac/migrations?ref=<rev>' --jq '.[].name'
```

After a lost volume the `db` container may be gone. The script then stops
`almanac` and `backup` and refuses, naming `mise run deploy -- --db-only`.
That command builds the images and starts `db` alone. Run it, then run
`scripts/restore` again.

#### What it checks

It refuses before it stops or drops anything when:

- the dump is the Go store's (it creates `store_schema_version`). `--go`
  restores that one;
- this stack was made live by a switch, and the dump is from before it. It
  lists the dumps that are new enough;
- the dump is missing or empty;
- the dump does not end with `-- PostgreSQL database dump complete`. A dump
  cut short before its post-data section restores without an error but with
  no primary keys;
- the dump holds its own `BEGIN;`, `COMMIT;`, `ROLLBACK;`, `ABORT;` or
  `START TRANSACTION;` statement on a line of its own, outside COPY data,
  strings and function bodies. psql's single transaction cannot hold a dump
  that ends its own, so a later error would leave a partial store. pg_dump
  writes such lines only around large objects, which almanac does not use;
- `pinned-<name>` already exists with other bytes. A retry with the original
  path must not replace the pinned copy, since `backup` may have dumped over
  the original since. Pass the `pinned-` file instead;
- for a lost volume, `--lost-at` is not a real local time (February 30, or an
  hour skipped for DST), or the dump was written at or after it.

Then it stops `almanac` and `backup`, because `backup` dumps as soon as it
finds no dump for today. It copies the dump to `pinned-<name>`, which the 14-day prune does
not match.

Before it drops the database, it dumps what is in it now to
`before-restore-<UTC time>.sql` in the same directory, which the prune does not
match either. If that dump fails, it stops there and drops nothing. After a lost
volume that file may hold an empty store.

Then it restores the pinned copy with `ON_ERROR_STOP` in one transaction. A
psql error leaves a partial or empty store and exits 1, with psql's error on
stderr. That failure, and any later one, prints the three commands that load the
`before-restore-` file back. They put back what was there and check nothing.
After more than one failed try, load the file from the first, since each later
one holds what the try before it left behind.

Next it moves `run_seq` to the current Unix time, so new run ids look like
`run-1796871621`. That is above every id the lost store issued, as long as
almanac started fewer runs than seconds passed since the last restore, and
it averages far below one run a second. The move uses `greatest`, so it
never moves the sequence back and a second restore is safe. Almanac orders
runs by time and uses the id text only to break a tie, so the gap does no
harm.

Last it reads the restored store, and prints `STOP:` and exits 1 when:

- the store holds no runs;
- `run_seq` is more than ten minutes behind the clock, so the move did not
  take;
- for a lost volume, the first run started at or after `--lost-at`. A dump
  from before the loss cannot fail this. It catches a dump whose file time
  is wrong, such as a copy or a file from another disk;
- for a bad migration, the store's migration is newer than
  `--want-migration`. Upstream almanac's migrators ignore versions they do
  not know, so the older build would start on the migrated schema without an
  error. The check leaves out the broker log's migrations, which share the
  table under versions from 20000000000001 up.

The migration check reads only almanac's own migrations. It ignores the
`deliveries` crate's, the broker log above, so a
dump taken after a bad `deliveries` migration passes it. That matters only
when the bad deploy bumped the `deliveries` crate. Then compare
`select max(version) from _sqlx_migrations where version >= 20000000000000`
in the restored store with the newest `deliveries` migration the older build
pins, before you start the stack.

After a `STOP` or any other refusal, `almanac` and `backup` stay stopped. Do
not start them. Run `scripts/restore` again with the `pinned-` file the
refusal names, or with another dump. The script
keeps no state between runs, so a failed run never reports an earlier
success.

#### Start the stack

On success the script prints `restore: ok`, the compose file and project it
restored, and the command for the case. If `BRINED_ALMANAC_COMPOSE_FILE` or
`BRINED_ALMANAC_COMPOSE_PROJECT` is set, it also warns that the store is not
the prod stack. Do
not run `docker compose start`, which would bring back the build that was
running.

- After a lost volume it prints `mise run deploy`. If deploy refuses over
  pending events, those came from the dump. Run
  `mise run deploy -- --allow-pending` only when the current build reads
  events that the build which wrote them queued.
- After a bad migration it prints
  `mise run deploy -- --rollback <older sha> --allow-pending`. The restored
  `pending` rows were written by the older build, so it reads them.

#### Close the orphans

The restored store has no record of the issues, skift nodes and taskwarrior
tasks that almanac filed after the dump, so Resolve never closes them. Some
get filed again under a new key, but not all. The Bugsink shipper keeps its
cursor in the `bugsink` volume, not `pgdata`, so Bugsink events from after
the dump are not sent again, and their first copies have no pair.

Once almanac has caught up, review everything filed since the dump's date.
The script prints that date and, for each tracker, the SQL that lists the
keys the restored store holds in the form that tracker stores them:

| Tracker     | Where the key is        | Form                                                                        |
| ----------- | ----------------------- | --------------------------------------------------------------------------- |
| GitHub      | issue body              | `<!-- almanac:{key} -->`                                                    |
| skift       | node label              | `'almanac-key:'\|\|left(encode(sha256(convert_to(key,'UTF8')),'hex'),16)` |
| taskwarrior | `almanac_key` attribute | the key itself                                                              |

Run the SQL through `docker compose -f compose.prod.yaml exec -T db psql -U
almanac -d almanac -tAc '<sql>'`, with the prefix from
[the gotchas](#gotchas-for-hand-typed-compose-commands). Each item filed
since the dump whose key is not in the list is an orphan, duplicated or not.
Close it, or keep it open by hand if the finding still holds. Once the stack
is healthy, delete the `pinned-` copy and the `before-restore-` file the script
names. If the `pinned-` one stays, the next restore of a dump with the same name
refuses.

#### Rehearse it

```sh
mise run restore:drill
```

`scripts/restore-drill` runs both cases through the commands above, on a
[throwaway project](#deploy-to-a-throwaway-project) with its own store. It
takes a few minutes and needs a clean tree. It checks these things:

- Every table in the restored store matches the store at the dump.
- The gate stops a store with no runs, and a store past `--want-migration`.
- A finding filed after the dump files again under a new run id.
- The older build runs an event that was pending in the dump.
- A build that will not start fails its rollback, and the good one comes back.
- A load that fails halfway leaves a `before-restore-` file, and the commands
  it prints bring the store back.
- A deploy works on a database that no almanac has migrated yet.

The bad migration is simulated: the drill adds a migration row and renames a
column. Run the drill after you change `scripts/deploy`, `scripts/restore` or
`compose.prod.yaml`. It prints `PASSED` only after its containers, volumes,
network and image tags are gone and prod's are unchanged.

First full pass, 2026-12-11: both cases restored and came back healthy.

## First deploy, 2026-11

Deployed 2026-11-08 from branch `prod-on-the-mac` at `6125d77`, after main
(almanac bumped to `416e8e6`) was merged in.

- Fence check from the Mac, puller key alone: `sessions` returned 12;
  `version`, `transcript ... --last 5`, a bare login, and piped shell input
  exited 2; pty and port forwarding were refused.
- `mise run image:smoke`: ok. The interim store held 0 pending events.
- Step 1, `mise run deploy --db-only`: db healthy on a new `pgdata` volume.
- Step 2, dump and restore: exit 0.
- Step 3, counts (interim, prod): `seen` 102, 102. `_sqlx_migrations` 5, 5.
  The almanac at `416e8e6` applied a sixth migration on its first start.
- Step 4, `mise run deploy`: db and almanac healthy; the deploy exited 1
  because the puller was still in its first pass. That pass pulled all 12
  sessions (51 MB, 49 MB of it one telegram session) in about 5 minutes, then
  went healthy. The puller's `start_period` is now 20 minutes so `up --wait`
  waits the pass out. `PULL_HOST=picklelab` resolved by MagicDNS, and `from=`
  held for the container.
- The almanac daemon was stopped before its second scan, with nothing filed,
  to preview step 5 on a copy. The preview: 162 clusters, 102 unchanged
  against the restored ids, 0 restored ids missing, 60 new. 10 of the new
  ones file (8 brineworks, 2 pickleclaw, dated 2026-10-30 to 2026-11-07);
  the rest file nothing.
- Hygiene: no private key and no GitHub token under `$STATE`.
- Going live, 19:53Z: the daemon's first scan ran 60 new clusters, 10 with a
  file effect, no warnings. It filed exactly the previewed 10: brineworks
  #135 to #142 and pickleclaw #79 and #80, for 20 and 19 open.
- `mise run prod -- backfill`: found 162, queued 0, unchanged 162.
  `mise run prod -- check`: ok.
- Restart: db and almanac came back healthy, but the puller crash-looped on
  `mktemp: : Permission denied`. A default tmpfs is 1777 on create and root
  755 after a restart, so uid 10002 lost its key directory. Fixed in
  `5bbecd8` with an explicit `mode=0700,uid=10002,gid=10002`; redeployed, and
  a second restart came back with all three healthy, the puller at 0
  restarts and a fresh `.last-pull`, `check` ok, and nothing new filed.

## Resolve deploy

The first deploy with the Resolve effect, which lets host-state close its own
tasks, changes two things that a running prod notices once. Neither recurs on
later deploys.

- Before it, let prod's pending events run on the old binary, and don't pass
  `--allow-pending`. A host-state event now carries an `outage` field, so one
  the old build queued is malformed on the new binary, and its delivery ID
  stays seen, so it never runs.
- After it, close by hand what the old build filed. The old build keyed each
  run by its outage, and a close resolves what `<host>.<check>` or
  `<host>.stale` filed, so it never reaches them. While such an outage lasts,
  the new build files nothing new for it either, because its delivery ID was
  already seen. List them with:

  ```sh
  task status:pending almanac_key.any: description~host-state:
  ```

  Close each one whose check has been ok for over an hour in
  `$STATE/host-state/<host>.json`, or whose host's report is current again.
  One that is still failing waits until it recovers.
  `tests/resolve_flow.rs` replays this upgrade in
  `a_task_filed_before_resolve_stays_open_until_closed_by_hand`.

Before the deploy, 2026-11-11: `53db253c` (timer-nikke-sync on picklelab) was
the only open task, and was closed by hand once the report showed the check ok
since 18:02Z.
