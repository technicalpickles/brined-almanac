# almanac-work on a runner VM, with no hands at the Mac

**Status:** design, 2026-12-06.

## Goal

`almanac-work` runs on its schedule with nobody at the Mac. Every human step,
setup included, is either done once or can be done from a phone. When a
scheduled run can't start, a taskwarrior task says so within a few hours.

## Why now

The two LaunchAgents from `scripts/install-almanac-work` have not run a case
since 2026-11-19. Each tick either skips under the budget rule or fails at its
first `gh issue list` with `automic vault: human approval required`. The cause is
the one the [host-state design](2026-11-10-host-state-design.md) measured: Automic
Vault approves by launcher, Claude-launched commands match an automatic rule, and
a launchd-launched `gh` matches none and waits for a person. The wrapper logs it
every two hours and nothing reads the log.

This is not specific to almanac-work. Any job launchd starts that needs a
hardened credential hits the same wall.

## Requirements

1. A scheduled run goes start to finish with nobody at the Mac.
2. Any human step after first setup can be done from a phone: rotate a token,
   pause the job, read a result.
3. The job holds its own credentials, scoped to what it does. It never uses
   Josh's `gh` login or his Claude login.
4. A run that can't start is loud, not a line in a log.
5. Automic Vault keeps guarding interactive sessions on the Mac unchanged. The
   fix is a separate path for unattended jobs, not a weaker vault.

## Decision

Run almanac-work in a dedicated OrbStack VM on the Mac, `almanac-runner`, as its
own Linux user, on systemd timers.

- **Still Mac compute.** The VM runs on the Mac's CPUs, which are the fastest
  available.
- **No Automic Vault in the path.** The VM is Linux and never talks to the broker.
- **Its own identity.** One unix account per trust boundary, as
  [thicket](https://github.com/ivy/thicket)'s vision puts it: "an agent's identity
  is a `(host, unix user)` pair". When thicket's agentd is adopted later, this
  account is the agent and nothing gets redone.

### Alternatives considered

- **`av bless --endorse-launcher` on the wrapper.** Smallest change, untested. It
  ties every later unattended job to the broker's launcher model, and the
  2026-11-08 broker outage showed that model failing for every caller at once.
- **pickled-coi.** It's already set up, but it is configured to act as Josh (his
  dotfiles, his tokens), gets rebuilt from upstream master, and runs spikes. A
  scoped job doesn't belong next to all of that.
- **Claude Code cloud scheduled tasks.** These lose the Mac-local inputs (the
  budget rule's transcripts, the pulled Brent transcripts) and the budget gate.
- **picklelab.** Always on but slower, and the inputs live on the Mac. It could
  be revisited if the Mac stops being the host (roadmap, "Moving the host to
  picklelab").

## Design

### The VM

- An isolated OrbStack Ubuntu VM named `almanac-runner` (no shared home, only the mounts below),
  with a user `runner` that has
  lingering enabled, so its systemd user timers run without a login.
- Packages: `git`, `gh`, `jq`, `python3`, `tzdata`, `coreutils`, and Claude Code,
  installed with the official installer for that user.
- Plugins: the ones the wrapper's preflight requires (today `pstack`), installed
  for `runner` from their marketplaces.
- A clone of this repository at `~runner/brined-almanac`, over HTTPS. The
  repository is public, so the clone and every `git pull` need no credential.
- The trust flag for that path is set in `~runner/.claude.json`, so
  `.claude/settings.json` allow rules load.

All of this comes from `scripts/runner-vm-bootstrap`, which is idempotent like
pickled-coi's `bootstrap.sh`: it creates what's missing and changes nothing
that's already right.

### Inputs, through the Mac mount

The VM is created `--isolated`, so it sees none of the Mac's files by default. It mounts three
Mac directories at their Mac paths, and nothing else. The run reads, through those mounts:

- `~/.claude/projects` on the Mac, for the budget rule's "did a session write
  recently" check. The wrapper takes the path from `ALMANAC_BUDGET_TRANSCRIPTS`,
  defaulting to `$HOME/.claude/projects` as today.
- `$BRINED_ALMANAC_STATE/transcripts` on the Mac, the Brent transcripts the prod
  puller writes, for `tool-calls.py`. The wrapper exports `BRINED_ALMANAC_STATE`
  pointing at the Mac's state directory.

It writes run logs to the Mac's `~/.local/state/brined-almanac/almanac-work/`,
also through the mount, so logs stay where they are today and the Mac's
host-state collector can read the marker below.

These paths are set in `~runner/.config/almanac-runner/env`, which the bootstrap
writes. They aren't in the repository, because the Mac's home path is a
per-machine fact.

`bootstrap-verify` checks that `find -mmin` on the mounted transcripts gives the
same answer as on the Mac. If the mount doesn't carry mtimes, the budget rule
would be wrong, and the design has to change.

### Credentials

Each credential lives in a 1Password vault, `almanac-runner`, that holds only
this job's credentials. That vault has its own read-only service account. The
prod vault `brined-almanac` holds prod secrets and is not shared with the VM.

| Credential | What it is | Scope | Rotated by |
|---|---|---|---|
| GitHub | fine-grained PAT | brineworks and pickleclaw: Issues read and write, Contents read, Pull requests read, Metadata read | Josh in GitHub's web UI and the 1Password app, both on a phone |
| Claude | `claude setup-token` output | Josh's plan, one year | Josh, at a shell once a year |
| 1Password | service account token for `almanac-runner` | read only, that vault only | Josh, at a shell |

At each tick the wrapper reads the PAT and the Claude token through `op read`,
using the service account token from a 0600 file in `~runner/.config/almanac-runner/`,
and exports `GH_TOKEN` and `CLAUDE_CODE_OAUTH_TOKEN` from inside the script.
Rotating the PAT is then an edit to a 1Password item, from a phone, and the next
tick picks it up.

The one step that needs a shell in the VM is placing the service account token,
once. It is planned for the Mac, because the host-state design treated Remote Login as off. If Josh can reach a shell on the Mac from his phone, this step works from there too.

A GitHub App replaces the PAT later: short-lived tokens, and comments signed as
the App. The roadmap already needs an App for the OSS-PR workflow. Out of scope here.

### The wrapper

`scripts/almanac-work-run` keeps its contract: preflight, budget rule, unworked
check, one `claude -p` case, summary. The changes:

- **The tick marker.** Every tick that finishes cleanly, skips included, writes
  the current epoch to `$log_dir/.last-ok-<repo>`. A tick that fails, or never
  starts, doesn't write it.
- **Credentials** come from the VM's `env` file and `op read`, as above, when
  the env file exists. On the Mac nothing changes, so the launchd path keeps
  working until cutover.
- **The budget rule** reads `ALMANAC_BUDGET_TRANSCRIPTS`.
- **The preflight** also fails if `gh auth status` fails, so a bad PAT is reported
  in the log and stops the tick. Today the first `gh` call finds it.
- **Before the run**, the checkout updates: `git -C "$repo_root" pull --ff-only`.
  This matches what the installer promises today ("the agent follows main like
  deploys do").

GNU and BSD differences are kept to the commands the wrapper already uses. The
wrapper already uses `date -u +%Y...` and `find -mmin`, which behave the same on both.

### Allow rules in the repository

Under `--print` a command outside the allow rules is denied. Today the repo's
`.claude/settings.json` allows only the two `gh issue comment` forms, and every
other command a run makes (`gh issue list`, `gh issue view`, `gh pr view`,
`gh search code`, `gh api repos/...`, `python3 .claude/skills/almanac-work/scripts/tool-calls.py`,
`mkdir -p .scratch/...`) passes because of Josh's user settings, which the
`runner` user doesn't have. Those rules move into the repo's
`.claude/settings.json`, scoped to brineworks and pickleclaw the way the comment
rules are, so the run behaves the same on either host. The list comes from the
commands in the last real run (2026-11-19) and the skill's Unattended section.

### Scheduling

`scripts/install-almanac-work` gets a `--systemd` mode. It writes one user
service and timer per repository, on the same calendar as the LaunchAgents
(brineworks on even hours, pickleclaw on odd ones, at minute 17),
`Persistent=false`, and logs to the same files. `--print` renders either form.

### Loud failure

A new check, `checks/almanac-work-age`, follows the `puller-age` shape. For each
repository it reads `.last-ok-<repo>`. It goes WARNING past 6 hours (three
missed ticks) and CRITICAL past 12. It runs in the Mac's existing host-state
collector (`checks/hosts/mac.conf`), so a stalled timer, a dead VM, a bad PAT,
or an expired Claude token becomes a taskwarrior task through the path that
already exists.

The marker lives in the mounted log directory, so the check sees exactly what
the VM wrote.

A sleeping Mac pauses the VM and stops writes to the marker. The collector
already handles that with the wake grace from the host-state design.

### taskwarrior, interim

almanac-work files follow-ups with `task add`. The VM has no taskwarrior. Sharing
`~/.task` over the mount risks two writers on one database, and a taskchampion
client in the VM copies a sync credential (the same question as task
`042f94e2`).

Interim: the VM installs no `task`, and the skill's Unattended section says that
when `task` isn't present, the run skips its taskwarrior reads and annotations, and follow-ups go in the proof comment under a
`Follow-ups` heading and are listed in the report under "not done". Whoever
reviews the run files them. This is revisited along with `042f94e2`.

### Cutover

1. A `--dry-run` case in the VM, started by hand by an agent session, produces
   the same shape of output as the 2026-11-09 dry run.
2. The systemd timers are enabled.
3. After the first scheduled tick in the VM writes its marker, the LaunchAgents
   are booted out and their plists removed. `install-almanac-work` with no flag
   is kept for a release, then removed.

### Who does what

| Step | Who | Needs |
|---|---|---|
| Wrapper, installer, check, bootstrap, runbook | an agent session, in a worktree, as a PR | nothing from Josh |
| Create the VM and run the bootstrap | an agent session | the PR's branch |
| Create the `almanac-runner` vault, the PAT, the service account, and the setup-token | Josh | a phone for the vault, PAT and service account; a shell for `claude setup-token` |
| Place the service account token in the VM | Josh, at the Mac | one command, from the runbook |
| Dry run, enable timers, cut over | an agent session | the token placed |

The agent session sends a push notification when it reaches Josh's steps, with
the runbook section to follow.

## Out of scope

- A GitHub App identity.
- thicket's agentd on the VM, which is the next step for mobile triggers and
  approvals.
- Incus and coi sandboxes for the worker, and the move to an almanac worker under
  ADR 1 (task `a151af57`).
- The prod compose stack. Its `av inject` path is the same class of problem, and
  this design is the pattern it can follow later.

## Risks

- **The Mac mount may not carry mtimes or permissions the way the wrapper
  expects.** `bootstrap-verify` checks it before anything is scheduled.
- **The Claude token has a hard one-year expiry.** `almanac-work-age` goes
  CRITICAL within 12 hours of it expiring, and the runbook records the date.
- **Two hosts read the same issue queue during cutover.** The LaunchAgents can't
  get past `gh` today, so they can't double-work a case. Cutover removes them
  anyway.
- **The public repository.** The bootstrap, env template and runbook name no
  tailnet hosts, private paths or secret values. `scripts/check-forbidden`
  runs on them as it does on everything else.
