# almanac-work runner VM Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** almanac-work runs on systemd timers in an `almanac-runner` OrbStack VM with its own credentials, and a Mac host-state check turns a stalled runner into a task.

**Architecture:** The existing wrapper `scripts/almanac-work-run` gains a tick marker, overridable paths, and a credential loader that reads a VM-only env file. A new check `checks/almanac-work-age` reads the marker from the Mac collector. `scripts/install-almanac-work --systemd` schedules it in the VM, and `scripts/runner-vm-bootstrap` builds the VM. Josh's steps are one batch in a new runbook.

**Tech Stack:** bash, jq, systemd user units, OrbStack (`orb`), 1Password CLI (`op`) with a service account, Claude Code CLI, gh.

**Spec:** `docs/superpowers/specs/2026-12-06-almanac-runner-vm-design.md`

Tasks are named by slug, and commits cite the slug. `wrapper-runner-mode` through `runner-vm-bootstrap` land as one PR. `josh-credentials` and `cutover` happen after it merges.

| Slug | Depends on | Who |
|---|---|---|
| `wrapper-runner-mode` | nothing | agent |
| `almanac-work-age` | nothing | agent |
| `systemd-installer` | nothing | agent |
| `repo-allow-rules` | nothing | agent |
| `runner-vm-bootstrap` | the four above | agent |
| `josh-credentials` | `runner-vm-bootstrap` merged | Josh |
| `cutover` | `josh-credentials` | agent |

## Global Constraints

- The repository is public. No tailnet hostnames, no Mac username or home path, and no secret values in any committed file. `scripts/check-forbidden` must pass.
- No inline env assignments in commands, docs or units (`FOO=bar cmd`). Values come from the env file, the script, or the unit's `EnvironmentFile=`.
- Calendar: brineworks on even hours, pickleclaw on odd hours, at minute 17.
- Tick marker: `$log_dir/.last-ok-<repo>`, holding the epoch seconds of the last tick that ended cleanly, skips included.
- `almanac-work-age`: WARNING at 21600s (6h), CRITICAL at 43200s (12h).
- 1Password: vault `almanac-runner`, items `github-pat` and `claude-setup-token`, field `credential`, read by a read-only service account scoped to that vault.
- VM: name `almanac-runner`, user `runner`, checkout `~runner/brined-almanac`, config dir `~runner/.config/almanac-runner/` (`env`, and `op-token` at mode 0600).
- The Mac's behavior is unchanged until `cutover`. The wrapper takes the runner path only when the env file exists.
- Every new shell script and test goes in hk.pkl's shellcheck list. Every new portable test goes in `mise.toml`'s `test:portable`.

## Review Focus

1. **The marker on failure.** A tick that fails preflight, the budget check, or `gh` must not write `.last-ok-<repo>`. A test pins each failure path (`wrapper-runner-mode`).
2. **A marker with garbage or a future time.** Expect UNKNOWN for non-numeric, and age clamped to 0 for a future time, as `puller-age` does (`almanac-work-age`).
3. **One repo stale, the other fresh.** The check reports the worst status and names the stale repo (`almanac-work-age`).
4. **`op read` failing (revoked token, network down).** The wrapper fails with a message naming the item, writes no marker, and never prints the secret (`wrapper-runner-mode`).
5. **`git pull --ff-only` failing on a diverged checkout.** The tick fails loudly and does not run against stale code (`wrapper-runner-mode`).

---

### Task: wrapper-runner-mode

**Files:**
- Modify: `scripts/almanac-work-run`
- Create: `scripts/almanac-work-run.test.sh`
- Modify: `hk.pkl` (shellcheck list), `mise.toml` (`test:portable`)

**Interfaces:**
- Consumes: nothing.
- Produces:
  - Env file `${ALMANAC_RUNNER_ENV:-$HOME/.config/almanac-runner/env}`, sourced when it exists. Keys: `BRINED_ALMANAC_STATE`, `ALMANAC_BUDGET_TRANSCRIPTS`, `ALMANAC_WORK_LOG_DIR`, `OP_TOKEN_FILE`.
  - `log_dir=${ALMANAC_WORK_LOG_DIR:-$HOME/.local/state/brined-almanac/almanac-work}`
  - `transcripts=${ALMANAC_BUDGET_TRANSCRIPTS:-$HOME/.claude/projects}`
  - Marker `$log_dir/.last-ok-<repo>`, written only for a repo argument (not for an issue URL or task uuid).

- [ ] **Step 1: Write `scripts/almanac-work-run.test.sh`** in the style of `checks/puller-age.test.sh`. Put stub `claude`, `gh`, `op`, `git` and `find`-free fixtures on a temp `PATH`. Each stub logs its argv to `$TMP/calls` and exits by an env-controlled code. Set `HOME=$TMP/home` and `ALMANAC_RUNNER_ENV=$TMP/env`. Cases, each asserting exit code and whether `$TMP/log/.last-ok-brineworks` exists:
  - `skip-budget`: a transcript in `$ALMANAC_BUDGET_TRANSCRIPTS` touched now, so the budget rule skips → exit 0, marker written.
  - `skip-nothing-unworked`: the `gh issue list` stub prints `0` → exit 0, marker written.
  - `run-ok`: `gh` prints `1`, the `claude` stub writes a minimal stream-json with a `result` line → exit 0, marker written, and the summary file exists.
  - `gh-auth-fails`: `gh auth status` exits 1 → exit 1, no marker.
  - `op-read-fails`: env file present, `op read` exits 1 → exit 1, no marker, stderr names `op://almanac-runner/github-pat/credential`, and stderr contains no line from the `op` stub's would-be secret.
  - `pull-diverged`: env file present, `git pull --ff-only` exits 1 → exit 1, no marker, and `claude -p` never called (check `$TMP/calls`).
  - `issue-url`: arg `https://github.com/technicalpickles/brineworks/issues/1` → no `.last-ok-*` written.
  - `no-env-file`: no env file → `op` never called and no `git pull`, so the Mac path is unchanged.

- [ ] **Step 2: Run it.** `scripts/almanac-work-run.test.sh` → FAIL on the marker, env and op cases.

- [ ] **Step 3: Change `scripts/almanac-work-run`:**
  - Source the env file when present, then derive `log_dir` and `transcripts` from the variables above.
  - `load_runner_credentials()`: only when the env file exists. `OP_SERVICE_ACCOUNT_TOKEN` comes from `$OP_TOKEN_FILE`, then `GH_TOKEN` and `CLAUDE_CODE_OAUTH_TOKEN` come from `op read op://almanac-runner/github-pat/credential` and `op read op://almanac-runner/claude-setup-token/credential`. All three are exported inside the script. A failure calls `fail` with the reference and never echoes a value.
  - `update_checkout()`: only when the env file exists. Runs `git -C "$repo_root" pull --ff-only --quiet`, or fails with "checkout at $repo_root could not fast-forward".
  - In preflight, add `gh auth status >/dev/null 2>&1 || fail "gh is not authenticated"`.
  - `mark_ok()`: writes `$(date +%s)` to `$log_dir/.last-ok-$repo` through a temp file and `mv`. Call it from `skip()` and after the summary line, only when `$1` has no `/` and isn't a uuid (`^[0-9a-f-]{36}$`). Since `skip` runs before `$1` is known globally, set `target=$1` right after argument parsing and have `mark_ok` read `target`.
  - Order: parse args, then the env file, credentials, preflight, `update_checkout`, budget, unworked, run.

- [ ] **Step 4: Run it.** `scripts/almanac-work-run.test.sh` → all `ok`. Then `shellcheck scripts/almanac-work-run scripts/almanac-work-run.test.sh` → clean.

- [ ] **Step 5: Commit**, citing `wrapper-runner-mode`.

### Task: almanac-work-age

**Files:**
- Create: `checks/almanac-work-age`, `checks/almanac-work-age.test.sh`
- Modify: `checks/hosts/mac.conf` (`CHECKS="puller-age stack-health almanac-work-age"`), `hk.pkl`, `mise.toml`

**Interfaces:**
- Consumes: the marker format from `wrapper-runner-mode`.
- Produces: a Nagios-shaped check. Env: `ALMANAC_WORK_LOG_DIR` (default `$HOME/.local/state/brined-almanac/almanac-work`), `ALMANAC_WORK_REPOS` (default `brineworks pickleclaw`), `ALMANAC_WORK_WARN` (21600), `ALMANAC_WORK_CRIT` (43200), `CHECK_NOW`.

- [ ] **Step 1: Write `checks/almanac-work-age.test.sh`**, copying `puller-age.test.sh`'s harness. With `CHECK_NOW=1794326400`, assert exact `"$rc $out"`:
  - both fresh (age 600): `0 ALMANAC-WORK OK - brineworks 600s, pickleclaw 600s | brineworks=600s;21600;43200 pickleclaw=600s;21600;43200`
  - brineworks at 21600: `1 ALMANAC-WORK WARNING - brineworks last ok 21600s ago, limit 21600s | ...` (compare up to ` |`)
  - pickleclaw at 43200: `2 ALMANAC-WORK CRITICAL - pickleclaw last ok 43200s ago, limit 43200s`
  - one critical and one warning: rc 2, and the critical repo named first
  - a marker missing for pickleclaw: `2 ALMANAC-WORK CRITICAL - pickleclaw has no ok tick recorded`
  - marker `abc`: `3 ALMANAC-WORK UNKNOWN - brineworks marker is not a timestamp`
  - marker in the future: treated as age 0, so OK

- [ ] **Step 2: Run it** → FAIL (no check).

- [ ] **Step 3: Write `checks/almanac-work-age`.** It loops over the repos, takes the worst status, ranked CRITICAL (2) > UNKNOWN (3) > WARNING (1) > OK (0), names the worst repo in the text, and prints perfdata for every repo with a readable marker.

- [ ] **Step 4: Run it**, then `checks/collect.test.sh` and `shellcheck` → all pass.

- [ ] **Step 5: Commit**, citing `almanac-work-age`.

### Task: systemd-installer

**Files:**
- Modify: `scripts/install-almanac-work`
- Create: `scripts/install-almanac-work.test.sh` (portable: it runs only `--systemd --print`)
- Modify: `hk.pkl`, `mise.toml`

**Interfaces:**
- Produces: `scripts/install-almanac-work --systemd [--print]`. For each repo it writes `~/.config/systemd/user/almanac-work-<repo>.service` and `.timer`, runs `systemctl --user daemon-reload`, and enables `--now` the timer. The launchd path and its flags are unchanged.

- [ ] **Step 1: Write the test.** Run `--systemd --print` with `HOME=$TMP/home` and the checkout set to the repo, then assert:
  - 4 units, delimited in the output by `# --- <filename>` header lines
  - `almanac-work-brineworks.timer` has `OnCalendar=*-*-* 00/2:17:00` and `Persistent=false`
  - `almanac-work-pickleclaw.timer` has `OnCalendar=*-*-* 01/2:17:00`
  - each service has `Type=oneshot`, `WorkingDirectory=<checkout>`, `ExecStart=<checkout>/scripts/almanac-work-run --when-idle <repo>`, and no `StandardOutput=` line, so output goes to the journal. There is no `EnvironmentFile=`: the wrapper sources the env file itself.
  - no `=` assignment appears inside `ExecStart`
  - `systemd-analyze verify` on the rendered files, when available (skip with a note otherwise)

- [ ] **Step 2: Run it** → FAIL.

- [ ] **Step 3: Implement** `render_systemd <repo> <first_hour>` beside `render`, plus the `--systemd` install path. Log through the journal, not a file, since the wrapper's own lines already carry a timestamp and the tick log lives in `$log_dir`.

- [ ] **Step 4: Run it** → pass, and `scripts/install-almanac-work --print` output is byte-identical to `main` (check with `diff`).

- [ ] **Step 5: Commit**, citing `systemd-installer`.

### Task: repo-allow-rules

**Files:**
- Modify: `.claude/settings.json`
- Modify: `.claude/skills/almanac-work/SKILL.md` (the Unattended section)

**Interfaces:** none.

- [ ] **Step 1: List the commands.** Pull every Bash command from the last real run's log on the Mac (the 2026-11-19 `*-brineworks.jsonl` under the almanac-work log dir) with `jq -r 'select(.type=="assistant")|.message.content[]?|select(.type=="tool_use" and .name=="Bash")|.input.command'`, and add the forms the skill's tables name.

- [ ] **Step 2: Add allow rules** for each `gh` form, scoped to `-R technicalpickles/brineworks` and `-R technicalpickles/pickleclaw` (or `repos/technicalpickles/<repo>/` for `gh api`, read-only GET only), plus `python3 .claude/skills/almanac-work/scripts/tool-calls.py *`, `mkdir -p .scratch/*`, `gh auth status`, `task add *`, `task * annotate *` and `task rc.uda.almanac_key.type=string *`. No `gh issue close`, no `gh pr merge`, no `git push`.

- [ ] **Step 3: Update the skill.** In Unattended, say the repo's settings carry every rule the run needs. When `command -v task` finds nothing (the runner VM), skip taskwarrior reads and annotations, put follow-ups in the proof comment under `## Follow-ups`, and list them under "not done".

- [ ] **Step 4: Verify** in a temp `HOME` with no user settings: `claude -p "/almanac-work brineworks --dry-run"` with the repo trusted in that temp `~/.claude.json`, then `jq '.permission_denials'` on the result line → `[]`, or every denial is a command the skill says not to run. Record the denial count in the commit message.

- [ ] **Step 5: Commit**, citing `repo-allow-rules`.

### Task: runner-vm-bootstrap

**Files:**
- Create: `scripts/runner-vm-bootstrap`, `docs/runbooks/almanac-runner.md`
- Modify: `hk.pkl`

**Interfaces:**
- Consumes: `install-almanac-work --systemd`, the wrapper's env keys, and the required plugin list (`pstack`, from the marketplace whose source is in the Mac's `~/.claude/plugins/known_marketplaces.json`).
- Produces:
  - `scripts/runner-vm-bootstrap [--verify]`, run on the Mac. It is idempotent.
  - Without `--verify`: `orb create ubuntu almanac-runner` if missing. Then inside it: create the user `runner`, `loginctl enable-linger runner`, apt `git jq python3 tzdata coreutils gh` and `1password-cli` from 1Password's apt repo, Claude Code via the official installer as `runner`, the marketplace and `pstack` plugin, the clone at `~runner/brined-almanac` (HTTPS, `main`), the trust flag in `~runner/.claude.json`, and `~runner/.config/almanac-runner/env`, rendered from the Mac's `$HOME`, with `OP_TOKEN_FILE=$HOME/.config/almanac-runner/op-token`. Timers are not installed.
  - With `--verify`: prints one line per check, `ok` or `FAIL`, and exits non-zero on any FAIL. The checks: the VM is running; `runner` lingers; every binary is present; the plugin is enabled; trust is set; the mount shows `$BRINED_ALMANAC_STATE/transcripts/.last-pull` and its mtime from inside the VM matches `stat -f %m` on the Mac to within 2s; the log dir is writable from the VM; and `op-token` exists with mode 600 (reported as `pending: Josh` when absent, not as a FAIL).

- [ ] **Step 1: Write the script.** Pass each in-VM step with `orb -m almanac-runner -u <user> bash <file>`, writing step scripts to a temp dir under `/private/tmp` (OrbStack mounts it; `bash -c` mangles quotes, per the vault's coi notes).

- [ ] **Step 2: Run it for real** on the Mac, then run `--verify`. Expected: every line `ok` except `op-token: pending: Josh`.

- [ ] **Step 3: Check that `claude auth status --json` in the VM reports `loggedIn: true`** with only `CLAUDE_CODE_OAUTH_TOKEN` set. This is deferred to `cutover`, step 1, because the token doesn't exist yet. If it doesn't report logged in, the preflight there switches to checking that the variable is non-empty.

- [ ] **Step 4: Run it again** and confirm it changes nothing: the second run prints only "already" lines.

- [ ] **Step 5: Write `docs/runbooks/almanac-runner.md`.** Sections: what runs where, Josh's one-time steps (the `josh-credentials` list, exact), rotating the PAT from a phone, the yearly setup-token, pausing (`systemctl --user disable --now almanac-work-<repo>.timer`, through `orb -m almanac-runner -u runner`), reading a run, and what `almanac-work-age` CRITICAL means. No hostnames, no home paths.

- [ ] **Step 6: Commit**, citing `runner-vm-bootstrap`. Open the PR for all five tasks, then send Josh a push notification that names the runbook's "One-time steps" section.

### Task: josh-credentials (Josh)

Phone:
1. In 1Password, create the vault `almanac-runner`.
2. On GitHub, create a fine-grained PAT. Owner technicalpickles, repositories brineworks and pickleclaw. Permissions: Issues read and write, Contents read, Pull requests read, Metadata read. Expiry 1 year. Save it as item `github-pat`, field `credential`.
3. In 1Password, create a service account with read access to `almanac-runner` only.

At the Mac:
4. `orb -m almanac-runner -u runner claude setup-token`, then save the output as item `claude-setup-token`, field `credential`.
5. Write the service account token to `~runner/.config/almanac-runner/op-token` at mode 600, using the runbook's exact command (a `read -s` prompt into the file, so the token isn't in shell history).
6. Tell the session "credentials done".

### Task: cutover

- [ ] **Step 1:** `scripts/runner-vm-bootstrap --verify` → all `ok`. Then, inside the VM as `runner`, `scripts/almanac-work-run pickleclaw --dry-run` → `success`, `denials=0`. Read the dry-run directory and compare its shape with the 2026-11-09 dry run noted in the skill.
- [ ] **Step 2:** In the VM, `scripts/install-almanac-work --systemd`, then `systemctl --user list-timers` shows both timers.
- [ ] **Step 3:** Wait for the first scheduled tick. Watch `.last-ok-<repo>` with the wait-for-it skill rather than a sleep loop. Then the Mac collector's `mac.json` shows `almanac-work-age` OK for that repo.
- [ ] **Step 4:** On the Mac, `launchctl bootout gui/$(id -u)/com.technicalpickles.brined-almanac.almanac-work.<repo>` for both repos, and remove the two plists.
- [ ] **Step 5:** Add a devlog entry, and file taskwarrior follow-ups: GitHub App replacing the PAT, taskwarrior in the VM (tie to `042f94e2`), removing the launchd mode from `install-almanac-work`, and thicket agentd on `runner`.
