# Runbook: the almanac-runner VM

farmhand runs unattended in an OrbStack VM on the Mac, as its own Linux user, with its own
credentials. The design is [2026-12-06-almanac-runner-vm-design.md](../design/2026-12-06-almanac-runner-vm-design.md).

## What runs where

| Piece | Where | What it does |
|---|---|---|
| `almanac-runner` | OrbStack VM on the Mac, Ubuntu, isolated | Hosts the job. User `runner` lingers, so its timers run with nobody logged in. The VM sees no Mac files except three mounted directories (below). |
| `/etc/nftables.conf` | VM, root's | [The firewall](#the-firewall): out to the internet and nowhere nearer, and nothing in. The bootstrap copies it from `runner/nftables.conf`. |
| `farmhand-<repo>.timer` | systemd user units for `runner` | brineworks at minute 17 of even hours, pickleclaw at minute 17 of odd hours. Each starts `scripts/farmhand-run --when-idle <repo>`. |
| `~runner/brined-almanac` | VM | A public HTTPS clone of `main`. Every tick resets it, deletes every untracked and ignored file but `.scratch/`, and fast-forwards it before anything in it runs, so no tracked or untracked file a run wrote runs later. Two places outlive a run: `.scratch/`, which holds what it wrote for a person to read, and `.git/`, which the reset leaves as it is, so the runner's settings deny edits there. |
| `~runner/.config/almanac-runner/env` | VM | Written by the bootstrap. Points the wrapper at the Mac's transcripts, state and log directory through the OrbStack mount. |
| `runner/mise.toml` | this repository; each tick copies it to `~runner/.config/mise/config.toml` from the clean checkout | Pins `gh`, installed by mise rather than apt, whose `gh` lags GitHub's API. The tick's pull brings a bump, and the tick installs it. The run calls that `gh` binary directly, with the mise shims off its PATH, so nothing the run writes is read by mise. The global config is a copy, never a link, because a run can write the checkout. The env file sets `MISE_IGNORED_CONFIG_PATHS` so the checkout's dev `mise.toml` doesn't load in an interactive shell. |
| `~runner/.config/almanac-runner/op-token` | VM, mode 600 | The 1Password service account token. Placed once, by hand. |
| 1Password vault `almanac-runner` | 1Password | `github-app` (fields `client-id` and `private-key.pem`, see "GitHub App"), and `github-pat` and `claude-setup-token`, field `credential`. Nothing else. |
| Run logs and `.last-ok-<repo>` | the Mac's farmhand log directory, written through the mount | Same place the LaunchAgents logged to. |
| `checks/farmhand-age` | the Mac's host-state collector | Turns a stale `.last-ok-<repo>` into a taskwarrior task. |
| `.awaiting-<repo>` and `checks/almanac-awaiting` | log directory; the Mac's host-state collector | Lists worked reports still open, and turns a day of them waiting into a taskwarrior task. |

`scripts/runner-vm-bootstrap` builds the VM and `scripts/runner-vm-bootstrap --verify` checks it.
Both run on the Mac and are safe to re-run.

The VM is created with OrbStack's `--isolated`, so it can't read or write the Mac's home. It mounts,
at the same paths as on the Mac, only what the job needs: `~/.claude/projects` (the budget rule
reads transcript times), the prod puller's `transcripts` directory under the brined-almanac state
directory (for `tool-calls.py`), and the farmhand log directory (run logs and markers). Mounts
are fixed when the VM is created. To change them, `orb delete almanac-runner` and run the bootstrap
again, then redo one-time step 5.

### The firewall

The VM can reach the public internet over IPv4, which covers GitHub, Anthropic, 1Password, npm and
mise. It refuses everything nearer: the Mac at every address, other VMs, containers, the LAN and the
tailnet. OrbStack's DNS and DHCP are the exceptions. It refuses all IPv6. Nothing can open a
connection into the VM, and a port opened in the VM isn't served on the Mac. `orb` shells still work.

The rules are `runner/nftables.conf`. They match mill-runner's, and a test fails if the two drift
apart. Merging a change to the file doesn't change the VM: run `scripts/runner-vm-bootstrap` again.
Root can add one host and port at a time in `/etc/nftables.d/*.nft`, and `--verify` prints whatever
is there.

To check it, run this on the Mac while another VM is running, since it tries to reach one:

```bash
scripts/runner-vm-bootstrap --verify
```

It checks that the VM's rules file is this checkout's, that exactly those rules are loaded, that they
load at boot, and that the tick's own check passes. Then it tries the Mac, the
other VMs and GitHub as `runner`, and tries a port in the VM from the Mac. It exits 1 on any `FAIL`.

A tick refuses to run without the firewall. Before anything else, `scripts/farmhand-run` asks
`/usr/local/lib/farmhand/firewall-loaded` whether the loaded rules are the ones in
`/etc/nftables.conf`. The check is root's, because only root can read the rules, and
`/etc/sudoers.d/farmhand-firewall` lets `runner` run that one command. Any failure, sudo's included,
fails the tick with the reason in the journal, and `farmhand-age` alerts once ticks stop finishing.
The bootstrap installs both files, so a VM without them refuses every tick until it runs.

To turn the firewall off, and farmhand with it:

```bash
orb -m almanac-runner -u root systemctl disable --now nftables.service
```

That drops every rule at once and keeps them off after a reboot, until the bootstrap runs again. To
put them back yourself, run the same command with `enable` in place of `disable`.

## One-time steps

Do these once. Steps 1 to 3 work from a phone. Steps 4 to 6 need a shell on the Mac, either at
the Mac or over SSH (from a phone SSH client works too). Over SSH, connect with `ssh -t` so `orb`
gets a terminal, and make sure the OrbStack app is running, since `orb` talks to it.

1. In 1Password, create a vault named `almanac-runner`.
2. On GitHub, create a fine-grained personal access token:
   - Resource owner: technicalpickles.
   - Repositories: only `brineworks` and `pickleclaw`.
   - Permissions: Issues read and write, Contents read-only, Pull requests read-only, Metadata read-only.
   - Expiration: 1 year.

   Save it in the `almanac-runner` vault as an item named `github-pat`, with the token in a field
   named `credential`.
3. In 1Password, create a service account with read access to the `almanac-runner` vault and
   nothing else. Keep its token on screen for step 5.
4. On the Mac (in person or over SSH), make the Claude token:

   ```bash
   orb -m almanac-runner -u runner claude setup-token
   ```

   It prints a URL. Open it in any browser (over SSH it can't open one for you), approve, and
   paste the code back. Save the token it prints in the `almanac-runner` vault as an item named `claude-setup-token`,
   field `credential`. Note the expiry date (one year out) in the item.
5. On the Mac (in person or over SSH), open a shell in the VM as `runner`:

   ```bash
   orb -m almanac-runner -u runner
   ```

   Then paste this line and, at the prompt, paste the service account token from step 3. The
   token isn't echoed and doesn't go into shell history.

   ```bash
   umask 077; read -rs -p 'service account token: ' t && printf '%s\n' "$t" >~/.config/almanac-runner/op-token && unset t && echo saved
   ```

   Type `exit` to leave the VM shell.
6. Check it on the Mac (in person or over SSH), from the repository checkout. Every line should say `ok`:

   ```bash
   scripts/runner-vm-bootstrap --verify
   ```

7. Tell the agent session "credentials done". It runs a dry run, enables the timers, and retires
   the LaunchAgents (the plan's `cutover` step).

## Names from before farmhand

The worker was called almanac-work until 2026-12-08, and the runner moved to `farmhand-<repo>` timers
that day. A runner that still has `almanac-work-<repo>` timers fails every tick, because
`scripts/almanac-work-run` is gone. Fix it from a shell in the VM as `runner`:

```bash
cd ~/brined-almanac && scripts/install-farmhand --systemd
```

It installs the `farmhand-<repo>` timers and removes any `almanac-work-<repo>` ones. Running it again
changes nothing.

Some names stayed on purpose. The `ALMANAC_WORK_*` environment variables and the log directory
`~/.local/state/brined-almanac/almanac-work/` are set when the VM is built, and the log directory
is a mount fixed at creation, so renaming them means rebuilding the VM. The `# almanac-case`
marker stays because comments already posted carry it. The VM is still `almanac-runner`.

## Rotating the GitHub token

From a phone:

1. On GitHub, regenerate the `github-pat` fine-grained token (or make a new one with the same
   scope from step 2).
2. In 1Password, paste the new value into `github-pat`, field `credential`.

The next tick reads it. Nothing in the VM changes.

## GitHub App

A GitHub App replaces the PAT. Each tick mints an installation token that expires within the hour
and reaches only the one repo that tick works, and the bot authors what the runner posts, so
GitHub notifies you about it. While the `almanac-runner` vault has an item named `github-app`, the
tick uses the App; without it, the tick reads `github-pat` as before. If minting fails the tick
fails, with no fallback to the PAT, so a broken App shows up at once instead of when the PAT
lapses too. The tick log says which one it used: `github: app token for <repo>` or
`github: PAT (no github-app item)`.

The App's settings are only on the web. Everything here works from a phone; request the desktop
site if the mobile layout hides a setting.

### One-time steps

1. **Create the App.** github.com, Settings, Developer settings, GitHub Apps, New GitHub App.
   - Name: something globally unique, like `technicalpickles-almanac`. Homepage URL: this repository.
   - Webhook: uncheck Active.
   - Repository permissions: Issues read and write, Contents read-only, Pull requests read-only.
     Metadata read-only is set for you. Nothing else, and never Workflows.
   - Where can it be installed: Only on this account.
   - Create it.
2. **Generate a private key.** On the App's page, Private keys, Generate a private key. The browser
   downloads a `.pem` file.
3. **Store it.** In 1Password, in the `almanac-runner` vault, create an item named `github-app`.
   Add a text field `client-id` with the Client ID from the App's page. Attach the `.pem` file,
   named `private-key.pem`. Then delete the downloaded file from the phone. If attaching a file
   is fiddly in the phone app, do this step at the Mac.
4. **Install it.** On the App's page, Install App, technicalpickles, Only select repositories:
   `brineworks` and `pickleclaw`.
5. **Watch issues.** On each of `brineworks` and `pickleclaw`, Watch, Custom, Issues. Issues the
   runner creates are authored by the bot, so you aren't subscribed to them as their author.
6. Tell the agent session "app done".

The `github-app` item is live as soon as it exists, so the next tick uses it. Do the cutover check
below before leaving the PAT behind.

### Cutover and rollback

Cutover:

1. Land the minter and the wrapper change (`scripts/github-app-token`, `load_runner_credentials`),
   and update the VM's checkout. The 55-minute tick timeout lands with them: installation tokens
   last an hour, so a run must not outlive one. Re-run `scripts/install-farmhand` for the
   timeout, and `scripts/runner-vm-bootstrap` for `openssl`.
2. Do the one-time steps.
3. Run one tick by hand on the VM and read its log. The timer's unit runs with `--when-idle`, so
   starting it can skip on the budget rule; run the wrapper without that flag instead:

   ```bash
   systemd-run --user --unit=almanac-cutover-check --collect ~/brined-almanac/scripts/farmhand-run brineworks
   journalctl --user --since -5min
   ```

   Read the journal without `-u`: the minter exits fast enough that journald can miss tagging its
   error with the unit. Confirm the log says `github: app token for brineworks`. To check the bot
   identity without waiting for a posted comment, mint a token and ask GraphQL for
   `{viewer{login}}`; it should be `<app-slug>[bot]`.
4. Done 2026-12-07: the preflight's `gh auth status` passes with an installation token, and
   `scripts/almanac-gh search-code` works with one.
5. Leave the PAT in place for a week of clean ticks.
6. Revoke the PAT on GitHub, delete `github-pat` from the vault, and remove the PAT branch from
   `load_github_credential` in `scripts/farmhand-run`.

Rollback, before step 6: rename or delete the `github-app` item in 1Password. The next tick
doesn't find it and reads `github-pat`. From a phone, no deploy. After step 6 there's no PAT to
fall back to, so rollback means making a new one from one-time step 2.

### Rotating the App key

1. On the App's page, generate a new private key. GitHub keeps the old one working until it's
   deleted.
2. In 1Password, replace the attachment on `github-app` with the new `.pem`.
3. After the next tick succeeds, delete the old key on the App's page.

Rotate yearly, with the Claude token, and right away if the vault or the VM is ever in doubt.
Deleting a key on GitHub cuts off every token minted from it within the hour.

### When minting fails

The tick log names the step: the vault read, the installation lookup, or the token request. A 401
can mean the VM's clock is off (the JWT is backdated a minute, which covers normal drift, not a VM
that slept). Check `date` on the VM. A 403 or 404 on the token request usually means the App isn't
installed on that repo or a permission change is waiting for you to accept it in the installation
settings. A 422 saying "The permissions requested are not granted to this installation" means the
App lacks one of the permissions the minter asks for (Issues write, Contents read, Pull requests
read, Metadata read): add it on the App's page, then accept the change on the installation.

## Moving farmhand to skift

**Not done.** As of 2026-12-15 farmhand reads GitHub issues and the VM can't reach skift: [the firewall](#the-firewall) refuses the tailnet on purpose. Before the switch, the firewall needs a narrow opening for skift and nothing else, which isn't designed yet. These are the other steps for Josh, in order. Nothing here happens by merging code: the source is `FARMHAND_SOURCE` in the VM's env file, and without it farmhand reads GitHub. [workflows.md](../workflows.md#farmhand) says what farmhand does with a node.

### 1. Give the VM access to skift (brined-almanac#108)

1. Decide the identity. The recommendation is a tailnet node for the VM, bound to a skift principal of its own, so its writes have their own name and can be cut off without touching the Mac. Two limits to know first:
   - Make it an `agent` principal, which `skift admin bootstrap` does with `--kind agent` since 0.5.4. A `user` may complete, drop and hold any node. farmhand's code never does, but skift wouldn't stop it. An agent is limited to the node it holds, and farmhand's calls work as one (checked 2026-12-15 on a throwaway skift).
   - skift knows the VM by its tailnet node, so every process on the VM has that access, the model's session included ([open question](../open-questions.md#is-comment-only-enough-for-farmhand-on-untrusted-input)).
2. Install Tailscale in the VM and join it with a tagged, single-use auth key. Allow that tag to reach skift and nothing else on the tailnet. The VM's firewall still refuses skift until it has the opening described above.
3. On the VM, print its stable id: `tailscale status --json | jq -r .Self.ID`.
4. On the skift host, bind it. Use a uid no other principal has: reusing one binds the VM to that principal. The command needs skift's database URL, as [skift's deploying guide](https://github.com/steading-ai/skift/blob/main/docs/deploying.md#serve-callers-on-other-machines) shows.

   ```bash
   skift admin bootstrap --kind agent --tailscale-node <stable id> <unused uid> technicalpickles
   ```

5. Pin skift in `runner/mise.toml`, through a PR, at the version the server runs. The first tick that reads skift installs it.
6. In the VM as `runner`, add skift's address to `~/.config/almanac-runner/env`. `scripts/runner-vm-bootstrap` keeps this line and the one in the next part when it rewrites the file.

   ```bash
   SKIFT_ADDRESS=http://<skift host>.<tailnet>.ts.net
   ```

### 2. Switch

1. Decide the GitHub reports that already have a result, with `scripts/almanac-close`. The switch files a node for every Bugsink issue still open, worked or not, and farmhand works each node once. A report closed first doesn't cost a second run.
2. Pause both timers ("Pausing" below).
3. Set `BUGSINK_ISSUES_DESTINATION=skift` in prod.env and redeploy, as step 3 of [bugsink-issues](../workflows.md#bugsink-issues) says. Wait for a scan, then check the nodes are there:

   ```bash
   skift node list -p brineworks -l almanac -l untrusted-input --status open
   ```

4. In the VM as `runner`, add `FARMHAND_SOURCE=skift` to `~/.config/almanac-runner/env`.
5. Do a dry run. It reads skift, claims nothing and posts nothing. It does start a model session.

   ```bash
   systemd-run --user --unit=farmhand-skift-check --collect ~/brined-almanac/scripts/farmhand-run brineworks --dry-run
   journalctl --user --since -15min
   ```

   The last line names the `comment.md` it would have posted. Read it.
6. Run one for real: the same command without `--dry-run`. The log should say `claimed brineworks#N` and then `commented on brineworks#N`. `skift node show brineworks#N` should show the comment and no claim.
7. Start both timers.
8. Close each old GitHub issue once its node exists, as step 4 of [bugsink-issues](../workflows.md#bugsink-issues) says.

### Deciding a worked node

Read the latest comment, then do one of these from the Mac. `scripts/almanac-close` is only for GitHub issues.

| The `close` map says | Command | Bugsink |
|---|---|---|
| `completed` | `skift complete brineworks#N --result "<why>"` | resolved |
| `not-planned` | `skift drop brineworks#N --reason other --detail "<why>"` | muted |
| `hold until <slug#M>` | `skift link <slug#M> brineworks#N` | nothing yet |

To have farmhand work a node again, resolve its result comments. skift has no command for that, only a patch operation, so this finds them and builds the patch. With no result to resolve it answers `a patch needs at least one operation`.

```bash
skift node show brineworks#N \
  | jq '{ops: [.comments[]? | select(.resolved_at == null and (.body | test("(?m)^#[ \\t]*almanac-case"))) | {resolve_comment: {comment_id: .id}}]}' \
  | skift patch apply - -p brineworks
```

### Going back

Remove `FARMHAND_SOURCE` from the env file. The next tick reads GitHub. Reports filed while the destination was `skift` exist only as nodes, so put `BUGSINK_ISSUES_DESTINATION` back too, with step 5 of [bugsink-issues](../workflows.md#bugsink-issues).

### When a skift tick fails

| Journal says | Cause | Fix |
|---|---|---|
| `could not list almanac nodes` | skift is down, or the VM isn't bound to a principal. The line above it has skift's own error | In the VM as `runner`, from `~`: `mise exec -- skift doctor --address <the SKIFT_ADDRESS in the env file>` |
| `skift ... did not answer in 60s` | skift took the call and sent nothing back | Look at the service on the skift host. The next tick tries again |
| `did not answer ... with ...` | skift, or something in front of it, sent an answer farmhand can't read. The line quotes the start of it | Run the same read by hand. If skift changed its answer, `scripts/farmhand-skift.sh` has to follow |
| `could not tell whether ... was claimed` | The claim and the question after it both got no answer | Nothing. If there is a lease, it runs out within an hour |
| `mise has no skift` | `runner/mise.toml` doesn't pin it | Part 1, step 5 |
| `could not comment on` | skift refused the result or didn't answer, three times. `lease is not live` above it means the run outlived its one-hour lease, or someone released it | Read the file the line names. If `could not note the crash` follows, the next tick takes the node again |
| `passing over brineworks#N: another ready node shares its almanac-key`, and the tick fails with `nothing left to claim` once only such nodes are left | A claim names a node by that label, so it can't choose between two ready nodes that share one. The rest of the queue is still worked | Find the pair and retire one (below) |
| `the run wrote no ...comment.md`, or `refused ...` | The run ended without a comment that passes the checks. The node has a crash comment and later ticks pass over it | Read the file in `~/brined-almanac/.scratch/`, then give the node another try (below) |
| `N crashed almanac nodes in brineworks (...), so no run starts` | Three nodes have an unresolved crash comment, or at least one has and nothing unworked is left. No session starts and no tick counts as clean until you act, so `farmhand-age` warns and then goes CRITICAL | If several crashed for one reason, the cause is probably not the reports: a lapsed Claude token, a usage limit. Fix it, then give the nodes another try (below). If one report crashes every run, work it yourself and add the label `mine` to its node (below), which takes it out of the count |
| `skip: another worker holds` | Another `almanac` node in that project is claimed | Nothing, or release that claim (below) |

A run that crashed leaves a comment that starts with `# almanac-crash` on its node, and farmhand passes over the node until that comment is resolved. Fix the cause first. A cause that isn't the report's, such as a lapsed Claude token or a stopped VM, marks one node each tick, up to three. Then every tick fails before it starts a run. This gives every crashed node in a project another try. With none it answers `a patch needs at least one operation`.

```bash
skift node list -p brineworks -l almanac --status open --page-size 1000 | jq -r '.nodes[]?.reference' \
  | while read -r ref; do skift node show "$ref" </dev/null; done \
  | jq -s '{ops: [.[].comments[]? | select(.resolved_at == null and (.body | startswith("# almanac-crash"))) | {resolve_comment: {comment_id: .id}}]}' \
  | skift patch apply - -p brineworks
```

To add `mine` to a node. `--label` replaces the whole set, and the node needs the `almanac` labels it has, so pass those too:

```bash
skift node show brineworks#N | jq -r '.node.labels[]'
skift update brineworks#N --label mine --label <each label it already has>
```

To find nodes that share an `almanac-key`, and retire the spare one, `brineworks#M`. Clear its labels first: dropping a node that still has the `almanac` label mutes its Bugsink issue.

```bash
skift node show brineworks#N | jq -r '.node.labels[]'
skift node list -p brineworks -l almanac-key:<hash> --status open | jq -r '.nodes[].reference'
skift update brineworks#M --label ''
skift drop brineworks#M --reason superseded --detail "same finding as brineworks#N"
```

To release a claim nobody is working on:

```bash
skift node show brineworks#N | jq -r .lease.id
skift release <that id> --reason preempted
```

## The yearly Claude token

`claude setup-token` tokens last a year. Before the date noted in the `claude-setup-token` item,
repeat one-time step 4 and overwrite the item's `credential` field. If it lapses first,
`farmhand-age` goes CRITICAL within 12 hours (see below).

## Pausing

Stop one repository's timer:

```bash
orb -m almanac-runner -u runner systemctl --user disable --now farmhand-brineworks.timer
```

Start it again:

```bash
orb -m almanac-runner -u runner systemctl --user enable --now farmhand-brineworks.timer
```

Use `farmhand-pickleclaw.timer` for the other one. A paused repo stops writing its marker, so
`farmhand-age` will flag it after 6 hours. That's expected.

To stop everything at once, stop the VM: `orb stop almanac-runner`.

## Tuning the budget rule

A tick runs only when no Claude Code transcript on the Mac has been written for the idle minutes
of the window it falls in. The windows live in `budget.toml` at the repository root; its comments
describe the format.

To change them, edit `budget.toml` on main, from GitHub's web editor on a phone or through a PR.
The VM pulls main before every tick, so the change applies at the next one. If the file doesn't
parse, ticks fail with "budget.toml is invalid" and `farmhand-age` flags them; CI runs
`scripts/budget-check --check` on it too.

Each `--when-idle` tick appends its decision to `ticks.jsonl` in the log directory: the time, the
repo, run or skip, which window applied, and how many minutes the Mac had been idle. Read it before
changing a number:

```bash
jq -r '[.at, .target, .decision, .window, .idle_minutes] | @tsv' ~/.local/state/brined-almanac/almanac-work/ticks.jsonl | tail -30
```

## Reading a run

Each case writes `<time>-<repo>.jsonl`, `.err` and `.summary.json` to the farmhand log
directory on the Mac (`~/.local/state/brined-almanac/almanac-work/`), as the LaunchAgents did.

The wrapper's own lines (skips, failures, the summary line) go to the journal in the VM:

```bash
orb -m almanac-runner -u runner journalctl --user -u farmhand-brineworks.service -n 50
```

Which worked reports are waiting on a decision, as of the last tick (see below):

```bash
jq -r '.reports[] | [.number, .latest_comment_at, .hold // "-", .url] | @tsv' ~/.local/state/brined-almanac/almanac-work/.awaiting-*
```

When the next ticks are due:

```bash
orb -m almanac-runner -u runner systemctl --user list-timers
```

## When farmhand-age goes CRITICAL

`farmhand-age` reads `.last-ok-<repo>` in the log directory. The wrapper writes it at the end
of every tick that finished cleanly, skips included. WARNING means no clean tick for 6 hours
(three missed ticks), CRITICAL means 12 hours, and "has no ok tick recorded" means it has never
written one.

Look at the journal for that repo (above). The usual causes:

| Journal says | Cause | Fix |
|---|---|---|
| `op could not read op://almanac-runner/...` | The service account token was revoked or the network is down | Replace `op-token` (one-time step 5) |
| `gh is not authenticated` | The GitHub token expired or lost access | Rotate it (above) |
| `claude CLI is not logged in`, or the summary line starts `error (` with `Not logged in` | The Claude token expired | Make a new one (one-time step 4) |
| `claude-setup-token/credential has whitespace or stray characters` | The token picked up a line break when it was copied from a wrapped terminal | Edit the 1Password item and remove the whitespace |
| `could not fetch ... from origin twice, a network or transport failure` | GitHub or the network was unreachable for both tries, 30 seconds apart. One of these is noise; the next tick tries again | Nothing, unless it repeats. Then check the VM's network: `orb -m almanac-runner -u runner sh -c 'cd ~/brined-almanac && git fetch'` |
| `checkout at ... could not fast-forward` | The fetch worked but the VM's clone has diverged from `main`. Each tick resets and cleans the checkout first (all but `.scratch/`), so a run's edits can't cause this; a local commit can | `orb -m almanac-runner -u runner sh -c 'cd ~/brined-almanac && git fetch -q && git reset --hard origin/main'` |
| Nothing new in the journal | The VM is stopped, or the timers are disabled | `orb start almanac-runner`, then `scripts/runner-vm-bootstrap --verify` and `list-timers` |

A Mac that slept pauses the VM too; the collector's wake grace covers that, so a short sleep
doesn't page.

## When almanac-awaiting warns

A worker run ends with a comment on the report, posted with the runner's token. Before the App
(2026-12-07) that was Josh's PAT, so GitHub didn't notify him; the bot's comments do notify him, but
a worked report can still sit open waiting on his decision with nothing pointing at it.
`almanac-awaiting` is what points at it.

Every `--when-idle` tick lists the repo's open almanac reports, budget skips included, and writes
`.awaiting-<repo>` in the log directory: the worked ones (at least one comment), each with its
number, URL, the time of its latest comment, and its hold, oldest first. The hold is the skift node in the
report's `<n>: hold until <slug#N>` line under `close:` in the latest `# almanac-case` block a
worker posted, or null. A failed write fails the tick, so `farmhand-age` catches it.

The check runs on the Mac, where `skift` is (it falls back to the mise shim, since launchd's PATH has no
mise directory). A hold can be a `slug#N`, or an old taskwarrior uuid, which the check maps to its node
through `skift search`, then `~/.local/state/skift-import/taskwarrior-map.json` ([ADR 0072](https://github.com/technicalpickles/dotfiles/pull/158)). It sorts each report:

| Report | Counts as |
|---|---|
| No hold | waiting on Josh |
| Hold node open | held: the next move is the node's, so no alert |
| Hold node done or dropped | waiting on Josh, to close it now the fix landed |
| Hold node not found, or a uuid with no node | waiting on Josh, since the hold can't be checked |

It goes WARNING whenever any report is waiting on Josh, and names the repo, the count, and each
issue with the hours since its latest comment:

```text
ALMANAC-AWAITING WARNING - brineworks 1 waiting (#180 20h hold 9ede4a4b completed), 2 held; pickleclaw 2 waiting (#92 528h, #126 9h)
```

The host-state scan files a task once a WARNING has held for 24 hours, so the task shows up about a
day after something started waiting. The task captures the line from when it was filed; read the
file (above) for the current list. Nothing closes the task when the check goes back to OK, so close
it once the reports are decided.

A missing `.awaiting-<repo>` reads as "not reported yet", and an old one still counts its waits up
to now. Neither is a new alert, because the wrapper writes the file on every clean tick, and ticks
that stopped are `farmhand-age`'s job. A file that doesn't parse, or a `skift` call that fails
(unreachable, not logged in), is UNKNOWN, never a quiet pass.

To clear it, decide each waiting report: close it, or hold it on a node. Close from the Mac with
`scripts/almanac-close <repo> <issue>`, run against the issue that carries the worker's proof. It reads
the `close:` map from the latest `# almanac-case` block (only comments by Josh's `technicalpickles`
account or the App's `technicalpickles-almanac[bot]` count, matched on the REST comment's user type
and exact login), refuses an issue without the `almanac`
label, never closes a `hold until` entry, prints the exact `gh issue close` commands and asks before
running them. Nothing in a comment is ever pasted or run. Commenting `close:` with
`<n>: hold until <slug#N>` inside a fenced block whose first line is `# almanac-case` holds it
the same way a worker does. A plain comment changes nothing, because any open report with a comment
counts as worked, and the wrapper doesn't check who wrote a comment (the bot and Josh both
count). While the check stays WARNING the scan files no new task, so a report worked in the
meantime shows up in the line without filing anything until the check has been OK once.
