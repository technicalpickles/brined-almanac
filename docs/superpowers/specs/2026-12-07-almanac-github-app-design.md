# A GitHub App for the almanac runner

**Status:** design, 2026-12-07. Review happens on the PR.

## Goal

The almanac-runner VM authenticates to GitHub as a GitHub App, using an installation token it
mints at the start of each tick, instead of the fine-grained PAT it reads today. The same App
grows into what M4 and M5 in the [roadmap](../../roadmap.md) need, one phase at a time.

## Why now

The [runner VM design](2026-12-06-almanac-runner-vm-design.md) shipped with a PAT and named the
App as the follow-up. The PAT has three problems:

- **Comments post as me.** GitHub doesn't notify you about your own activity, so a worker verdict
  on an issue I filed never reaches my inbox. I only see it if I go looking.
- **It lives for a year.** Anything that reads it once can use it until it expires or I revoke it.
- **It's the wrong shape for M4.** Opening pull requests, the worker runner, and continue-work all
  need an App anyway, following upstream's [deploying guide](https://github.com/steading-ai/almanac/blob/main/docs/deploying.md).

## Requirements

1. A tick runs with a token that expires within the hour and can reach only the repository that
   tick works.
2. Comments and issues the runner posts are authored by the App's bot, so I get notified.
3. Every human step, setup and rotation included, works from a phone.
4. The App's private key never enters `claude -p`'s environment, argv, or the filesystem outside
   1Password.
5. Cutover and rollback are each one change in 1Password.

## The App

### One App or two

One App, which I'll call `almanac-runner` here (the real name has to be globally unique on GitHub,
so the slug may differ). Least privilege comes from three layers inside it:

| Layer | Set by | What it limits |
|---|---|---|
| App permissions | the App's settings | the ceiling for every installation |
| Installation | which repos I select at install | which repos any token can see |
| Minted token | the `repositories` and `permissions` fields of the token request | what one tick can do |

A second App would only help if its key lived in a different trust boundary. Both keys would sit
in the same `almanac-runner` vault, read by the same `runner` user, so whoever gets one gets both.

mill is that different boundary (2026-12-15). Its App, `technicalpickles-mill`, has its key in a vault
of its own, read only by root in [a VM of its own](../../runbooks/mill-runner.md).

There's one case where that flips, and it's for M4 to decide. Upstream's broker
acts on every repository its App is installed on, and its guide says going live "needs the
installation narrowed to one". If M4 adopts the broker as-is, the broker's activity boundary is
its installation, and it shouldn't inherit the almanac-work repos by accident. If that's the
route, the broker gets its own App with its own key and vault. If M4's worker runner mints narrowed
tokens the way this design does, it keeps using this App. If upstream mints narrowed tokens
itself ([steading-ai/almanac#44](https://github.com/steading-ai/almanac/issues/44)), the broker
can share this App too, and the question goes away.

### Permissions, by phase

| Phase | Installed on | Repository permissions |
|---|---|---|
| Now (replaces the PAT) | brineworks, pickleclaw | Issues read and write, Contents read, Pull requests read, Metadata read |
| M4 (PRs, worker runner) | fair-game repos | add Contents write and Pull requests write; Checks read, Actions read, Commit statuses write if upstream's effects need them |
| M5 (maintained tier) | add maintained-tier repos | no new permissions expected |

No account permissions. No webhook for now: the runner polls on its timer, so the App's webhook
stays inactive until something needs it. Never grant Workflows, for the reason upstream gives:
without it, GitHub refuses any push that touches `.github/workflows`.

Adding a permission later means GitHub asks me to accept it on each installation. That's a banner
in the installation settings, and it works from a phone.

## Minting a token at tick time

### What 1Password holds

A new item in the `almanac-runner` vault, `github-app`:

| Field | What |
|---|---|
| `client-id` | the App's client ID, from its settings page |
| `private-key.pem` | the private key GitHub downloads, attached as a file |

No installation ID. The minter looks it up with the App's JWT, which saves me a copy-paste and
survives a reinstall.

### The steps

A new script, `scripts/github-app-token <repo>`, prints one installation token on stdout and
nothing else. It uses only what the VM already has: bash, `openssl`, `jq`, `curl`, and `op`.
(`openssl` isn't in the bootstrap's package list, but `ca-certificates` depends on it, so it's
there. The bootstrap's `--verify` should check for it anyway.)

1. Read the client ID and the key with `op read`. The key stays in a shell variable, never
   exported, never written to disk. `openssl` gets it through a file descriptor.
2. Build the JWT: header `{"alg":"RS256","typ":"JWT"}`, claims `iat` = now minus 60 seconds (clock
   drift), `exp` = now plus 9 minutes (GitHub's limit is 10), `iss` = the client ID. Base64url both
   parts with `openssl base64 -A | tr '+/' '-_' | tr -d '='`, sign with
   `openssl dgst -sha256 -sign /dev/fd/3 -binary`, and base64url the signature.
3. `GET /users/technicalpickles/installation` with the JWT, for the installation ID.
4. `POST /app/installations/<id>/access_tokens` with this body, narrowed to the one repo the tick
   works and to the permissions it needs:

   ```json
   {"repositories": ["brineworks"],
    "permissions": {"issues": "write", "contents": "read", "pull_requests": "read", "metadata": "read"}}
   ```

5. Print `.token`.

Both requests go through `curl` with the `Authorization: Bearer` header fed on stdin
(`curl -H @-`), so the JWT never shows up in a process list. `gh api` would put it in the
environment, and it sends `token` rather than `Bearer`.

Don't check the token's length or prefix. GitHub's docs warn that newer installation tokens use a
longer stateless format.

Upstream's broker does this in Go with the key in an env var (`GITHUB_APP_PRIVATE_KEY`, one line,
`\n` for newlines). Same mechanism, different language: the runner is a bash wrapper and doesn't
need a Go binary for 40 lines of `openssl`.

### Wiring it into the wrapper

`load_runner_credentials` in `scripts/almanac-work-run` currently reads `github-pat`. It changes to:

- If the `github-app` item exists, export `GH_TOKEN="$(scripts/github-app-token "$repo")"`. If
  minting fails, the tick fails, loudly, the same way a bad `op read` does today. No fallback to the
  PAT inside a tick, because a silent fallback hides a broken App until the PAT expires too.
- If it doesn't exist, read `github-pat` as today.

Another session is editing that function as I write this, so the wrapper change belongs to the
implementation plan, not this PR.

### The one-hour limit

Installation tokens last an hour. The systemd service allows 90 minutes
(`TimeoutStartSec=90min` from `scripts/install-almanac-work`), and the four run summaries on the Mac
so far took 0 to 3 minutes. Lower the timeout to 55 minutes so a run can't outlive its token. A
run killed at 55 minutes is a clear failure. A run whose `gh` calls start returning 401 halfway
through a case could leave a half-posted verdict.

If real runs start approaching the cap, the fix is a refresher that rewrites a per-tick
`GH_CONFIG_DIR/hosts.yml` every 45 minutes. Not worth building until a run needs it.

## Notifications

The almanac filer opens issues as me (every recent `almanac`-labelled issue in both repos is
authored by `technicalpickles`), so I'm subscribed to each one as its author. When the App's bot
comments on them, that's someone else's activity, and GitHub notifies me. That covers the main
case: verdicts on filed reports.

Issues the worker creates itself (`scripts/almanac-gh create`) will be authored by the bot, so I'm
not subscribed to them. Two ways to cover that:

- Set a custom watch on brineworks and pickleclaw for Issues. One setting per repo, on a phone. I
  couldn't read the current watch setting from here, since the API needs the `notifications` scope.
- Have the skill `@`-mention me in issues it creates. Both repos are private, so that's fine, but it
  adds a rule to the skill for something a watch setting already does.

Go with the watch setting.

The skill's "only a worker or Josh comments" rule and `almanac-harvest`'s comment-URL parsing don't
look at authors, so neither changes.

## Allow rules

Nothing in `.claude/settings.json` or `scripts/almanac-gh` has to change. The rules match commands,
not identities, and `almanac-gh`'s repo check stays as a second guard behind the narrowed token.

Things to confirm in the cutover dry run, because I can't confirm them from docs:

- **`gh auth status`.** It's allowed and the preflight runs it. With an installation token, `GET
  /user` fails, and I'm not sure every `gh` version reports that as logged in. If it fails, the
  preflight switches to `scripts/almanac-gh get <repo> ''` or similar.
- **`scripts/almanac-gh search-code`.** GitHub's docs page for code search doesn't say which token
  types it accepts. If installation tokens are refused, the skill falls back to `get` on known paths
  for that step.

`Bash(gh auth token*)` stays denied. The token `claude -p` can reach is narrower and shorter-lived
than the PAT it replaces, and the key itself never reaches it.

## One-time steps (runbook draft)

This section moves into [the runner runbook](../../runbooks/almanac-runner.md) with the
implementation. Every step works from a phone. GitHub's App settings are only on the web, so use
the browser, and request the desktop site if the mobile layout hides a setting.

1. **Create the App.** github.com, Settings, Developer settings, GitHub Apps, New GitHub App.
   - Name: something unique, like `technicalpickles-almanac`. Homepage URL: this repository.
   - Webhook: uncheck Active.
   - Repository permissions: Issues read and write, Contents read-only, Pull requests read-only.
     Metadata read-only is set for you. Nothing else.
   - Where can it be installed: Only on this account.
   - Create it.
2. **Generate a private key.** On the App's page, Private keys, Generate a private key. The browser
   downloads a `.pem` file.
3. **Store it.** In 1Password, in the `almanac-runner` vault, create an item named `github-app`.
   Add a text field `client-id` with the Client ID from the App's page. Attach the `.pem` file,
   named `private-key.pem`. Then delete the downloaded file from the phone.
4. **Install it.** On the App's page, Install App, technicalpickles, Only select repositories:
   brineworks and pickleclaw.
5. **Watch issues.** On each of brineworks and pickleclaw, Watch, Custom, Issues.
6. Tell the agent session "app done". It runs a dry run on the VM and reports.

If attaching a file in the 1Password app turns out fiddly on a phone, step 3 is the one to do at the
Mac.

### Rotating the key

1. On the App's page, generate a new private key. GitHub keeps the old one working until it's
   deleted.
2. In 1Password, replace the attachment on `github-app` with the new `.pem`.
3. After the next tick succeeds, delete the old key on the App's page.

Rotate yearly, the same cadence as the Claude token, and right away if the vault or the VM is ever
in doubt. Deleting the key on GitHub cuts off every token minted from it within the hour.

## Cutover and rollback

**Cutover.**

1. Land `scripts/github-app-token` with tests, the wrapper change, the 55-minute timeout, and the
   runbook section.
2. I do the one-time steps above.
3. The agent runs one tick by hand on the VM with `--dry-run`, then one live tick on whichever repo
   has an open, uncommented report, and checks the comment's author is the bot.
4. Leave the PAT in place for a week of clean ticks.
5. Revoke the PAT on GitHub, delete `github-pat` from the vault, and remove the PAT branch from
   `load_runner_credentials`.

**Rollback**, before step 5: rename or delete the `github-app` item in 1Password. The next tick
doesn't find it and reads `github-pat`, as it does today. From a phone, no deploy.

After step 5 there's no PAT to fall back to. Rollback then means making a new PAT from the
runbook's existing steps.

## Risks

- **The vault holds a long-lived key.** The 1Password service account can read the App key, and
  the key can mint tokens with the App's full permissions on every installed repo until it's
  rotated. That's about the same blast radius as the PAT today. The win is in what `claude -p` can
  reach, which is narrower. Phase M4's write permissions raise the stakes, which is when splitting
  the vault per App earns a look.
- **`gh` behavior with installation tokens** (above): `gh auth status` and code search are the two
  unknowns. The dry run settles both before the PAT goes away.
- **Clock skew on the VM.** A JWT with `iat` in the future is rejected. The 60-second backdate
  covers normal drift. A VM that slept for a while could be further off, so the minter's error
  message should mention the clock.
- **App permission changes need acceptance.** When M4 adds write permissions, the existing
  installation keeps the old grant until I accept, and tokens requesting the new permissions fail
  until then. That's a loud failure, which is what we want.

## Out of scope

- The wrapper and script changes themselves. That's the implementation plan, after this lands.
- Webhooks, and upstream's broker. M4 decides whether the broker shares this App (see "One App or
  two").
- The almanac filer's own identity. It files issues as me through a different credential, and
  that's why the notification story above works.
- The github-notifications source in M5. The notifications API takes user tokens, not installation
  tokens, so this App can't read my notifications. The roadmap's line that private repos "follow
  once the M4 App can read them" needs a second look when M5 starts.
