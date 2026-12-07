# Runbook: the almanac-runner VM

almanac-work runs unattended in an OrbStack VM on the Mac, as its own Linux user, with its own
credentials. The design is [2026-12-06-almanac-runner-vm-design.md](../superpowers/specs/2026-12-06-almanac-runner-vm-design.md).

## What runs where

| Piece | Where | What it does |
|---|---|---|
| `almanac-runner` | OrbStack VM on the Mac, Ubuntu, isolated | Hosts the job. User `runner` lingers, so its timers run with nobody logged in. The VM sees no Mac files except three mounted directories (below). |
| `almanac-work-<repo>.timer` | systemd user units for `runner` | brineworks at minute 17 of even hours, pickleclaw at minute 17 of odd hours. Each starts `scripts/almanac-work-run --when-idle <repo>`. |
| `~runner/brined-almanac` | VM | A public HTTPS clone of `main`. Every tick fast-forwards it before running. |
| `~runner/.config/almanac-runner/env` | VM | Written by the bootstrap. Points the wrapper at the Mac's transcripts, state and log directory through the OrbStack mount. |
| `~runner/.config/almanac-runner/op-token` | VM, mode 600 | The 1Password service account token. Placed once, by hand. |
| 1Password vault `almanac-runner` | 1Password | `github-pat` and `claude-setup-token`, field `credential`. Nothing else. |
| Run logs and `.last-ok-<repo>` | the Mac's almanac-work log directory, written through the mount | Same place the LaunchAgents logged to. |
| `checks/almanac-work-age` | the Mac's host-state collector | Turns a stale `.last-ok-<repo>` into a taskwarrior task. |
| `.awaiting-<repo>` and `checks/almanac-awaiting` | log directory; the Mac's host-state collector | Lists worked reports still open, and turns a day of them waiting into a taskwarrior task. |

`scripts/runner-vm-bootstrap` builds the VM and `scripts/runner-vm-bootstrap --verify` checks it.
Both run on the Mac and are safe to re-run.

The VM is created with OrbStack's `--isolated`, so it can't read or write the Mac's home. It mounts,
at the same paths as on the Mac, only what the job needs: `~/.claude/projects` (the budget rule
reads transcript times), the prod puller's `transcripts` directory under the brined-almanac state
directory (for `tool-calls.py`), and the almanac-work log directory (run logs and markers). Mounts
are fixed when the VM is created. To change them, `orb delete almanac-runner` and run the bootstrap
again, then redo one-time step 5.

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

## Rotating the GitHub token

From a phone:

1. On GitHub, regenerate the `github-pat` fine-grained token (or make a new one with the same
   scope from step 2).
2. In 1Password, paste the new value into `github-pat`, field `credential`.

The next tick reads it. Nothing in the VM changes.

## The yearly Claude token

`claude setup-token` tokens last a year. Before the date noted in the `claude-setup-token` item,
repeat one-time step 4 and overwrite the item's `credential` field. If it lapses first,
`almanac-work-age` goes CRITICAL within 12 hours (see below).

## Pausing

Stop one repository's timer:

```bash
orb -m almanac-runner -u runner systemctl --user disable --now almanac-work-brineworks.timer
```

Start it again:

```bash
orb -m almanac-runner -u runner systemctl --user enable --now almanac-work-brineworks.timer
```

Use `almanac-work-pickleclaw.timer` for the other one. A paused repo stops writing its marker, so
`almanac-work-age` will flag it after 6 hours. That's expected.

To stop everything at once, stop the VM: `orb stop almanac-runner`.

## Tuning the budget rule

A tick runs only when no Claude Code transcript on the Mac has been written for the idle minutes
of the window it falls in. The windows live in `budget.toml` at the repository root; its comments
describe the format.

To change them, edit `budget.toml` on main, from GitHub's web editor on a phone or through a PR.
The VM pulls main before every tick, so the change applies at the next one. If the file doesn't
parse, ticks fail with "budget.toml is invalid" and `almanac-work-age` flags them; CI runs
`scripts/budget-check --check` on it too.

Each `--when-idle` tick appends its decision to `ticks.jsonl` in the log directory: the time, the
repo, run or skip, which window applied, and how many minutes the Mac had been idle. Read it before
changing a number:

```bash
jq -r '[.at, .target, .decision, .window, .idle_minutes] | @tsv' ~/.local/state/brined-almanac/almanac-work/ticks.jsonl | tail -30
```

## Reading a run

Each case writes `<time>-<repo>.jsonl`, `.err` and `.summary.json` to the almanac-work log
directory on the Mac (`~/.local/state/brined-almanac/almanac-work/`), as the LaunchAgents did.

The wrapper's own lines (skips, failures, the summary line) go to the journal in the VM:

```bash
orb -m almanac-runner -u runner journalctl --user -u almanac-work-brineworks.service -n 50
```

Which worked reports are waiting on a decision, as of the last tick (see below):

```bash
jq -r '.reports[] | [.number, .latest_comment_at, .hold // "-", .url] | @tsv' ~/.local/state/brined-almanac/almanac-work/.awaiting-*
```

When the next ticks are due:

```bash
orb -m almanac-runner -u runner systemctl --user list-timers
```

## When almanac-work-age goes CRITICAL

`almanac-work-age` reads `.last-ok-<repo>` in the log directory. The wrapper writes it at the end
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
| `checkout at ... could not fast-forward` | The fetch worked but the VM's clone has diverged from `main`, most likely from a run editing tracked files | `orb -m almanac-runner -u runner sh -c 'cd ~/brined-almanac && git fetch -q && git reset --hard origin/main'` |
| Nothing new in the journal | The VM is stopped, or the timers are disabled | `orb start almanac-runner`, then `scripts/runner-vm-bootstrap --verify` and `list-timers` |

A Mac that slept pauses the VM too; the collector's wake grace covers that, so a short sleep
doesn't page.

## When almanac-awaiting warns

A worker run ends with a comment on the report, posted with the runner's token. That's Josh's
token, so GitHub doesn't notify him, and a worked report can sit open waiting on his decision with
nothing pointing at it. `almanac-awaiting` is what points at it.

Every `--when-idle` tick lists the repo's open almanac reports, budget skips included, and writes
`.awaiting-<repo>` in the log directory: the worked ones (at least one comment), each with its
number, URL, the time of its latest comment, and its hold, oldest first. The hold is the task in the
report's `<n>: hold until <task uuid>` line under `close:` in the latest `# almanac-case` block a
worker posted, or null. A failed write fails the tick, so `almanac-work-age` catches it.

The check, which runs on the Mac where taskwarrior is, sorts each report:

| Report | Counts as |
|---|---|
| No hold | waiting on Josh |
| Hold task pending or waiting | held: the next move is the task's, so no alert |
| Hold task completed or deleted | waiting on Josh, to close it now the fix landed |
| Hold task not in taskwarrior | waiting on Josh, since the hold can't be checked |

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
that stopped are `almanac-work-age`'s job. A file that doesn't parse, or a `task` call that fails,
is UNKNOWN.

To clear it, decide each waiting report: close it, or hold it on a task. Commenting `close:` with
`<n>: hold until <task uuid>` inside a fenced block whose first line is `# almanac-case` holds it
the same way a worker does. A plain comment changes nothing, because any open report with a comment
counts as worked, and the wrapper can't tell a worker's comment from Josh's (both post with his
token). While the check stays WARNING the scan files no new task, so a report worked in the
meantime shows up in the line without filing anything until the check has been OK once.
