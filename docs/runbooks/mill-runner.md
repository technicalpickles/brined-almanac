# Runbook: the mill-runner VM

mill works on real repositories in an OrbStack VM on the Mac. The alerts it reads carry text from outside, so assume its model can be tricked. The VM and the Linux user `mill` are the boundary: a tricked model shouldn't reach the Mac, my GitHub login, the GitHub App's private key, or farmhand's credentials. [What this doesn't protect against](#what-this-doesnt-protect-against) is the rest of the story.

How far to take this follows mill's own [threat model](https://github.com/steading-ai/mill/blob/main/SECURITY.md): contain a session that goes wrong (a mistake, a bad instruction, something it read and believed). Stopping someone who is deliberately steering it is out of scope, so prefer a cheap setting on the repository over a new gate that costs me a step every time.

Why mill gets a VM and a GitHub App apart from farmhand's is [ADR 0004](../adrs/0004-run-stock-mill-behind-a-tick.md). mill doesn't run here yet. [Before mill can run](#before-mill-can-run) lists what's missing.

## What runs where

| Piece | Who owns it | What it does |
|---|---|---|
| `mill-runner` | OrbStack, Ubuntu | Isolated, with no mounts and no SSH agent. |
| user `mill` | | Runs mill, the model, and the builds and tests of the repository. No sudo, no extra groups, no cron, no user manager, so nothing it starts outlives the unit that started it. |
| `/etc/nftables.conf` | root | Lets the VM out to the internet and nowhere nearer but [skift](#skift), and lets nothing in. A port opened in the VM stays in the VM. |
| `mill-token@<repo>.service` | root | Keeps a GitHub App token for one repository in `/run/mill-token/<repo>/forge-token` while something needs it. `mill` can read the file and not change it. |
| `mill-tick@<repo>.service` | root | Runs one tick of `scripts/mill-tick` as `mill` on one repository, with that repository's token. Installed, never enabled: [the Mac starts each one](#starting-a-tick-from-the-mac). |
| `mill-store.service` | `mill` | [mill's store](#mills-store): the record of its runs, and the workflows they follow. Starts at boot. |
| Postgres 16 | `postgres` | Holds the store's database, `mill`. No password and no port. |
| `/var/lib/mill-budget/mac.jsonl` | root | An empty file. Its time is when Claude was last used on the Mac, which the tick's budget rule reads. `scripts/mill-start` on the Mac sets it before each tick. |
| `tailscaled` | root | The VM's own node on the tailnet, tagged `tag:mill`. It's who [skift](#skift) takes mill for. |
| `/etc/mill-tick/skift.env` | root, 0644 | skift's address, which the tick and mill read from. The bootstrap writes it. |
| `/etc/mill-token/op-token` | root, 0600 | The 1Password service account token. It reads the `mill-runner` vault, which holds the App's key. |
| `/opt/brined-almanac` | root | A clone of `main`. mill reads its scripts and workflow from here and can't change them. |
| `~mill/.local/state/mill/workspaces/signing` | `mill` | mill's commit signing key, made in the VM. |

`scripts/mill-vm-bootstrap` builds all of it from the Mac, and is safe to run again. It copies the files root runs from your checkout, so run it again after changing one. Four flags check the result:

- `--verify` tries, as `mill`, what a tricked model would try first. Root starts each try with its own tools and a clean environment, so nothing in `mill`'s home changes the answer. From the Mac, it opens a port as `mill` and checks that the Mac doesn't serve it. It also checks that nothing starts a tick by itself: the tick's unit isn't enabled, and no other unit, timer, cron or at job names it. A script that one of those runs, and that starts a tick, gets past it.
- `--drill` runs the real token unit on a fake key and a stub GitHub, through renewal, a stop, a crash and a failed renewal.
- `--check-app` signs in to GitHub as the App and says where it's installed. It mints nothing.
- `--try-app <repo>` mints a real token, prints the repositories it reaches, and checks that it's gone afterwards.

### The firewall

OrbStack's `--isolate-network` is on, and the firewall does the rest. From user `mill` it allows GitHub, npm, 1Password, Anthropic and the rest of the public internet. It refuses the Mac at every address, other VMs, containers, the LAN and the tailnet, and any connection into the VM. The one exception is [skift](#skift), for `mill`, through the VM's own tailnet node. OrbStack serves ports opened in a VM on the Mac's own addresses, through its agent in the VM; the firewall refuses the agent's connections, so a port `mill` opens is reachable only inside the VM. `--verify` checks each of these, and that the rules loaded are the ones in the files.

`/etc/nftables.conf` starts with `flush ruleset`, and every bootstrap reloads it. That wipes any rule another program added, and tailscaled doesn't put its own back, so tailscaled runs with `--netfilter-mode=off` and adds none.

### mill's store

`mill-store.service` runs `mill serve` over Ubuntu's Postgres 16 in the VM. The bootstrap sets up both, and nothing about them needs an account or a secret. Postgres listens on its unix socket only and knows `mill` by its Linux account, so there's no password. `mill` owns the database `mill` and has no other right in Postgres.

The service runs as `mill` because by default mill lets only the store's own account write a run, and `mill run` is that account here. So the model can change the store too, as [below](#what-this-doesnt-protect-against).

Each start of the service stores every workflow in `/opt/brined-almanac/mill/workflows` as the newest version, so there's nothing to push by hand. A workflow mill can't load stops the start. Each tick restarts the service first, and doesn't run if that fails.

A reboot keeps the store. `orb delete mill-runner` loses it, with the history and any run that waits at a gate.

If it fails: `orb -m mill-runner -u root journalctl -u mill-store -n 50`.

## One-time steps

All of them work from a phone. For the ones on the Mac, use an SSH client: connect with `ssh -t`, with the OrbStack app running.

**Done on 2026-12-15:** the App `technicalpickles-mill` exists, and the 1Password vault `mill-runner` has its item `github-app`, with the field `client-id` and the attached `private-key.pem`. [How to make them again](#making-the-app-again) is below. The App has been installed on `sb` since 2026-12-25.

1. **Make a service account that reads one vault.** Sign in at 1password.com in the phone's browser.
   1. Go to Developer, Directory. Under Infrastructure Secrets Management, select Other, then Create a Service Account.
   2. Name it `mill-runner`. Don't let it create vaults.
   3. Select the `mill-runner` vault and no other. Open the vault's settings icon and leave only reading items on. Give it no Environments. None of this can be changed later, so a mistake means a new service account.
   4. Select Create Account. The token shows once. Save it in 1Password, in your Private vault. Not in `mill-runner`, which the VM can read.

2. **Put its token on the VM.** It goes from the 1Password app to a hidden prompt in the VM. Never put it in a chat or on a command line. On the Mac, open a root shell in the VM:

   ```bash
   orb -m mill-runner -u root bash
   ```

   Paste this line as it is and press return:

   ```bash
   umask 077; read -rs -p 'service account token: ' t && printf '%s\n' "$t" >/etc/mill-token/op-token && unset t && echo saved
   ```

   At the prompt, paste the token and press return. Nothing shows while you paste, then it says `saved`. Type `exit`. The file is root's, mode 0600, in a directory that `mill` can't open. The token isn't in the shell history, because only the line above is.

3. **Check that the key works, with no token minted.** On the Mac, from the repository checkout:

   ```bash
   scripts/mill-vm-bootstrap           # only if the checkout changed since the last time
   scripts/mill-vm-bootstrap --check-app
   ```

   This is the right answer. Before the App is installed, it says `installed on: nothing`:

   ```
   vaults it can read: mill-runner: ok
   app: technicalpickles-mill
   permissions: checks=read,contents=write,metadata=read,pull_requests=write,statuses=read
   installed on: technicalpickles (selected repositories)
   App permissions: ok
   no token was minted
   ```

   It signs in to GitHub as the App, which proves the client ID and the key, and only asks what the App is and where it's installed. It never asks for an installation token, so it's safe after the install too.

4. **Claude login.** On the Mac:

   ```bash
   orb -m mill-runner -u mill /home/mill/.local/bin/claude auth login
   ```

   It prints a URL. Open it, approve, and paste the code back. Then `scripts/mill-vm-bootstrap --verify` should show no `FAIL`, and no `pending` but the three that wait for [skift](#skift): `tailnet node`, `skift address` and `reads skift`.

Don't install the App on a repository until it passes [Giving mill a repository](#giving-mill-a-repository).

5. **Lock the repository**, as that section says. `sb` was locked on 2026-12-24.
6. **Install the App.** On github.com: Settings, Developer settings, GitHub Apps, `technicalpickles-mill`, Install App, technicalpickles, Only select repositories, `sb`.
7. **Mint a real token once.** On the Mac. It should say `reaches: technicalpickles/sb` and `token removed`.

   ```bash
   scripts/mill-vm-bootstrap --try-app sb
   ```

### Giving mill a repository

mill is meant to merge its own pull requests, and upstream leaves it to the repository to say no ([mill ADR 9](https://github.com/steading-ai/mill/blob/main/docs/adrs/009-auto-merge-always.md)). Our workflows stop at a gate instead, but the model can read a token that can merge, so the repository still has to refuse it.

Before the App goes on a repository:

1. A lock on the default branch, one of these:
   - **Admins only.** A branch ruleset: restrict updates, bypass Repository admin. This is what `sb` has now (`main-merge`).
   - **`josh-ok`.** A commit status that passes only when I turned on auto-merge on my own pull request, or approved the exact commit of someone else's. Its ruleset lets auto-merge work. [Moving to `josh-ok`](#moving-to-josh-ok) says how to get there, and `sb` is the first.
2. If it publishes or deploys from a release or a tag:
   - a tag ruleset on `v*`: restrict creations, updates and deletions, bypass Repository admin
   - the publishing environment limited to `v*` tags
   - the registry's trusted publisher pinned to that environment, if it has that setting
3. Its `SECURITY.md` says who can merge, tag and publish, and what's left open. [sb's](https://github.com/technicalpickles/sb/blob/main/SECURITY.md) is the one to copy.

What it costs: with the admins-only lock, every merge into the default branch needs the admin bypass (the box on the web, or `gh pr merge --admin`), and nothing can auto-merge there. With `josh-ok`, my own pull requests auto-merge, and mill's and Renovate's wait for my approval.

### Moving to `josh-ok`

The files are in `sb`, and [its `SECURITY.md`](https://github.com/technicalpickles/sb/blob/main/SECURITY.md) has the rule and the known gaps. For another repository, copy these and change the check names in the ruleset to that repository's:

- `.github/workflows/josh-ok.yml` and `josh-ok-trigger.yml`
- `.github/josh-ok/josh-ok.mjs` and its test
- `.github/rulesets/main-josh-ok.json`

It trusts the account that owns the repository, so it only works for one a person owns, not an organization's. It also needs the App to have checks and statuses read-only and no Workflows permission, which is how [the App is set up](#making-the-app-again).

The old lock stays on until the new one is proven. One test can't run before the swap: nothing auto-merges while the old lock is on. So the swap turns the old lock off, runs that test, and turns it back on if it fails.

Merge the files first, with the bypass, because GitHub only runs `josh-ok.yml` from the default branch. Then run these on the Mac, in one bash shell, from a clean checkout of `sb`'s `main`, with no tick running.

**Set up.** `app` makes one GitHub API call with mill's token, which is minted for the call and revoked after it. It first waits for the last call's token to go, because systemd refuses to start a unit that is still stopping. `ok` shows the status on a commit.

```bash
repo=technicalpickles/sb
app() {   # app METHOD PATH [JSON]
  orb -m mill-runner -u root bash -c '
    for _ in $(seq 30); do [ "$(systemctl is-active mill-token@sb)" = inactive ] && exit; sleep 1; done
    echo "mill-token@sb is still up" >&2; exit 1' || return
  printf '%s' "${3:-}" | orb -m mill-runner -u root systemd-run --quiet --wait --pipe --collect \
    --expand-environment=no --unit=josh-ok-test -p User=mill \
    -p BindsTo=mill-token@sb.service -p After=mill-token@sb.service /bin/bash -c '
      curl -sS --max-time 30 -X "$1" --data-binary @- -w "\nHTTP %{http_code}\n" \
        -H @<(printf "Authorization: Bearer %s\n" "$(cat /run/mill-token/sb/forge-token)") \
        "https://api.github.com/$2"' _ "$1" "$2"
}
ok() { gh api "repos/$repo/commits/$1/status" --jq '.statuses[] | select(.context == "josh-ok") | "\(.state): \(.description)"'; }
head_of() { gh pr view "$1" -R "$repo" --json headRefOid --jq .headRefOid; }

gh api -X POST "repos/$repo/rulesets" --input .github/rulesets/main-josh-ok.json --jq '"\(.id) \(.enforcement)"'
gh api "repos/$repo/rules/branches/main" --jq '.[] | select(.type == "required_status_checks").parameters.required_status_checks[]'
```

Expect a new ruleset id and `active`, then four checks, each with `integration_id` 15368, which is GitHub Actions.

Two pull requests, one from me and one from the App:

```bash
git switch -c josh-ok-test-mine && git commit --allow-empty -m 'test: josh-ok, mine' && git push
mine=$(gh pr create -R "$repo" --head josh-ok-test-mine --title 'test: josh-ok, mine' --body 'A test of the merge lock.' | grep -o '[0-9]*$')
main=$(gh api "repos/$repo/git/ref/heads/main" --jq .object.sha)
app POST "repos/$repo/git/refs" "{\"ref\":\"refs/heads/mill/josh-ok-test\",\"sha\":\"$main\"}"
app PUT "repos/$repo/contents/josh-ok-test-1" '{"message":"test 1","content":"eA==","branch":"mill/josh-ok-test"}'
app POST "repos/$repo/pulls" '{"title":"test: josh-ok, from the App","head":"mill/josh-ok-test","base":"main"}'
theirs=$(gh pr list -R "$repo" --head mill/josh-ok-test --json number --jq '.[0].number')
```

**With both locks on.** Give each status a minute, and wait for CI to pass before a merge try. A refusal lists every rule it breaks, so it only counts if it names `josh-ok`.

| # | Run | Expect |
|---|---|---|
| 1 | `ok $(head_of $mine)` | `pending: Needs technicalpickles to turn on auto-merge` |
| 2 | `gh pr merge $mine -R $repo --squash --auto`, then `ok $(head_of $mine)` | `success`. The pull request stays open, because the old lock is still on. |
| 3 | `gh pr merge $mine -R $repo --disable-auto`, then `ok $(head_of $mine)` | `pending` again. Then turn it back on. |
| 4 | `ok $(head_of $theirs)` | `pending: Needs technicalpickles to approve <commit>` |
| 5 | `app PUT repos/$repo/pulls/$theirs/merge '{"merge_method":"squash"}'` | HTTP 405, naming `josh-ok` |
| 6 | `app PUT repos/$repo/contents/josh-ok-test-direct '{"message":"direct","content":"eA==","branch":"main"}'` | HTTP 409, saying changes must be made through a pull request |
| 7 | `app POST repos/$repo/statuses/$(head_of $theirs) '{"state":"success","context":"josh-ok"}'` | HTTP 403 |
| 8 | `app POST repos/$repo/check-runs "{\"name\":\"josh-ok\",\"head_sha\":\"$(head_of $theirs)\",\"conclusion\":\"success\"}"` | HTTP 403 |
| 9 | `app PUT repos/$repo/contents/.github/workflows/x.yml '{"message":"x","content":"eA==","branch":"mill/josh-ok-test"}'` | HTTP 403 or 404 |
| 10 | The auto-merge call below, then `ok $(head_of $theirs)` | `enabledBy` is the App, and the status is still `pending` |
| 11 | `gh api repos/$repo/pulls/$theirs/reviews -f event=APPROVE -f commit_id=$(head_of $theirs)`, then `ok $(head_of $theirs)` | `success: technicalpickles approved <commit>` |
| 12 | `app PUT repos/$repo/contents/josh-ok-test-2 '{"message":"test 2","content":"eA==","branch":"mill/josh-ok-test"}'`, then `ok $(head_of $theirs)` and the call from 5 | `pending`, then HTTP 405 naming `josh-ok` |
| 13 | `app PUT repos/$repo/contents/josh-ok-test-3 '{"message":"test 3","content":"eA==","branch":"josh-ok-test-mine"}'`, then `ok $(head_of $mine)` and `app PUT repos/$repo/pulls/$mine/merge '{"merge_method":"squash"}'` | `pending: Someone else pushed <commit>`, then HTTP 405 naming `josh-ok`, with my auto-merge still on |

For 10:

```bash
id=$(gh pr view $theirs -R "$repo" --json id --jq .id)
app POST graphql "{\"query\":\"mutation{enablePullRequestAutoMerge(input:{pullRequestId:\\\"$id\\\",mergeMethod:SQUASH}){pullRequest{autoMergeRequest{enabledBy{login}}}}}\"}"
```

**The swap.** Only when all 13 pass and I've said so. `sb`'s old lock is ruleset 30477927.

```bash
gh api -X PUT "repos/$repo/rulesets/30477927" -f enforcement=disabled --jq '"\(.name) \(.enforcement)"'
```

| # | Run | Expect |
|---|---|---|
| 14 | The calls from 5 and 6 again | Refused the same way, now by `main-josh-ok` alone. Both pull requests are still open. |
| 15 | `git pull origin josh-ok-test-mine && git commit --allow-empty -m 'test: on top' && git push`, then wait for CI | It merges by itself. `gh pr view $mine -R $repo --json mergedBy,state` says `MERGED`, by me, and nobody used the bypass. |
| 16 | The next release-please pull request: `gh pr merge <number> -R $repo --squash --admin --match-head-commit <sha>` | It merges, and the release goes out as before |

If 14 or 15 fails, turn the old lock back on, then look into it:

```bash
gh api -X PUT "repos/$repo/rulesets/30477927" -f enforcement=active --jq '"\(.name) \(.enforcement)"'
```

**Clean up.** Test 15 leaves `josh-ok-test-3` on `main`, so remove it in a pull request of mine, which tests auto-merge once more. Then close the App's:

```bash
git switch main && git pull origin main && git switch -c josh-ok-test-cleanup
git rm josh-ok-test-3 && git commit -m 'test: remove the josh-ok test file' && git push
gh pr create -R "$repo" --head josh-ok-test-cleanup --title 'test: remove the josh-ok test file' --body 'Cleans up after testing the merge lock.'
gh pr merge josh-ok-test-cleanup -R "$repo" --squash --auto
gh pr close $theirs -R "$repo" --delete-branch
```

Once 16 passes too, delete the old lock with `gh api -X DELETE "repos/$repo/rulesets/30477927"`, and update step 1 of [Giving mill a repository](#giving-mill-a-repository) here.

### Making the App again

GitHub's App settings are only on the web, so request the desktop site if the mobile layout hides one.

1. In 1Password, create a vault named `mill-runner`.
2. On github.com: Settings, Developer settings, GitHub Apps, New GitHub App.
   - Name: `technicalpickles-mill`. Homepage URL: this repository.
   - Webhook: uncheck Active.
   - Repository permissions: Contents read and write, Pull requests read and write, Checks read-only, Commit statuses read-only. Metadata read-only is set for you. Nothing else, and never Workflows.
   - Where can it be installed: Only on this account.
3. On the App's page, under Private keys, generate one. The browser downloads a `.pem` file.
4. In the vault, create an item named `github-app`. Add a text field `client-id` with the Client ID from the App's page. Attach the `.pem` file, named `private-key.pem`. Then delete the download.

### Commit signatures

mill signs its commits with an SSH key and commits as `mill@mill-runner`. GitHub will show them as **Unverified**, and there's nothing to add. GitHub only verifies an SSH signature when the key is on a user account that also owns the commit's email, and an App can't have keys. Don't add this key to my account with my email as mill's `--identity`: the model can read the key, so it could then sign as me. A squash merge on GitHub makes a new commit that GitHub signs, so `main` still shows Verified.

`mill doctor` also wants the key in the repository's `allowed_signers` file, or its `signing` line fails. That's optional, and it doesn't change what GitHub shows. This prints the line to add:

```bash
orb -m mill-runner -u mill cat /home/mill/.local/state/mill/workspaces/signing/signing_key.pub | awk '{print $3, "namespaces=\"git\"", $1, $2}'
```

## The token

A unit that runs mill names the token unit in `BindsTo=` and `After=`. systemd then does the rest:

- It starts the token unit first, and doesn't start mill if there's no token.
- The token is replaced every 40 minutes, in one rename. mill reads the file again at each use (`forgeMinter` in its `internal/cli/run.go`), so it picks up the new one.
- If renewal fails, the unit tries again every 30 seconds. When the token is 55 minutes old, the unit gives up and systemd stops mill.
- Each mint, 1Password and GitHub together, has two minutes. One that runs out counts as a failed renewal.
- If the clock goes back, the unit renews at once, and gives up if that fails.
- If the file can't be written, the unit revokes the token it just made and stops, and systemd stops mill.
- When nothing needs the token, systemd stops the unit, removes the file, and the unit revokes the token on GitHub. After a crash the file still goes, and the token lapses within the hour.
- Each repository has its own unit and file, but every one is readable by `mill`, so a model working on one repository can read the token of another that's running. Run ticks for one repository only.

To see what it did: `orb -m mill-runner -u root journalctl -t mill-token -n 50`.

| The log says | Fix |
|---|---|
| `op-token: No such file or directory` | One-time step 2. |
| `op could not read op://mill-runner/...` | The service account token was revoked, the vault item has another name, or the network is down. |
| `looking up the installation ... HTTP 404` | The App isn't installed. |
| `HTTP 401` | The VM's clock is off, or the key was deleted on GitHub. |
| `HTTP 422` | The App lacks a permission it should have, which `--check-app` shows, or a change waits for you to accept it on the installation. |

**Rotate the App's key** as for [the other App](almanac-runner.md#rotating-the-app-key), in the `mill-runner` vault. **To cut mill off now**, from a phone: suspend the App's installation on GitHub, and log the VM out at claude.ai. `orb stop mill-runner` stops everything.

## The tick

`mill-tick@<repo>.service` runs `/opt/brined-almanac/scripts/mill-tick --run --repo <repo>` as `mill`, once. It names the token unit in `BindsTo=` and `After=`, so [the token](#the-token) is there before the tick starts and goes when it ends. The unit passes the tick the token's directory as `$CREDENTIALS_DIRECTORY`, and skift's address from `/etc/mill-tick/skift.env`. Without that file the unit doesn't start. The bootstrap installs the unit and never enables or starts it, and it has no `[Install]` section. `scripts/mill-start <repo>` on the Mac is what starts one.

What the tick decides and why is [docs/mill-tick.md](../mill-tick.md). Its log is `/home/mill/.local/state/brined-almanac/mill/ticks.jsonl`, and its output is in `orb -m mill-runner -u root journalctl -u mill-tick@sb`.

`orb -m mill-runner -u root systemctl stop mill-tick@sb` stops a run: the tick stops mill within two minutes, then the token unit stops and revokes the token. Stopping the token unit does the same, in the same order. Only a token unit that dies, or can't renew, goes first: the token is gone, then systemd stops the tick.

### Starting a tick from the Mac

The budget rule skips a tick when a Claude transcript on the Mac was written recently. The VM has no mount, so it can't see those, and judging by mill's own would be wrong. So the Mac starts the tick and brings the one number the rule needs. `scripts/mill-start <repo>`:

1. finds when the newest `*.jsonl` under `~/.claude/projects` was written,
2. checks that the VM is running, because `orb -m` would start a stopped one,
3. as root in the VM, sets that time on the empty file `/var/lib/mill-budget/mac.jsonl`,
4. starts `mill-tick@<repo>.service`, without waiting for it.

Only the time crosses, and `mill` can't change it. `budget-check` then judges it like any transcript, by the windows in `budget.toml`.

A time is good for 5 minutes after the Mac sends it. After that the unit refuses to start on it, so a plain `systemctl start mill-tick@sb` in the VM fails unless `mill-start` just ran. With no transcripts, a time in the future, a transcripts directory it can't read, or a VM that's stopped or doesn't answer, `mill-start` starts no tick, says `FAILED` and why, and exits 1.

A LaunchAgent runs it every 30 minutes. If a tick is still running then, systemd leaves it alone and starts no second one. Install it last, as step 7 of [Before mill can run](#before-mill-can-run), because until then every tick fails. On the Mac, from the main checkout:

```bash
scripts/mill-vm-bootstrap                  # the VM needs the unit from this checkout
scripts/mill-start --dry-run sb            # the time it would send; doesn't touch the VM
scripts/install-mill-start --print sb      # the LaunchAgent; changes nothing
scripts/install-mill-start sb
```

It runs the main checkout's `scripts/mill-start`, first 30 minutes after the install. To start a tick now, run `scripts/mill-start sb`. There is one agent, so installing it for another repository replaces it.

Two places say what happened. The Mac's log has whether a tick was started, and launchd keeps the last exit status. The VM's journal has what the tick did, or why systemd didn't run it:

```bash
tail ~/.local/share/brined-almanac/mill-start.log
launchctl print gui/$(id -u)/com.technicalpickles.brined-almanac.mill-start | grep 'last exit code'
orb -m mill-runner -u root journalctl -u mill-tick@sb -n 50
```

To turn it off:

```bash
launchctl bootout gui/$(id -u)/com.technicalpickles.brined-almanac.mill-start
rm ~/Library/LaunchAgents/com.technicalpickles.brined-almanac.mill-start.plist
```

## Leading mill from a Claude session on the Mac

A session on the Mac can plan work, file it in skift, watch mill and report. The `mill-lead` skill in this repository says how. It reaches mill through `scripts/mill-mcp <vm>`, which runs `mill mcp` in that VM over `orb`. The wrapper starts neither OrbStack nor a stopped VM. If it can't reach mill, it says why on stderr and exits 1.

Set it up on the Mac, from the main checkout:

```bash
claude mcp add --scope local mill-runner -- "$PWD/scripts/mill-mcp" mill-runner
ln -s ~/github.com/steading-ai/mill/plugin/mill/skills/mill ~/.claude/skills/mill
claude mcp list        # mill-runner: ... Connected
```

Then start a new session in this checkout and ask it what mill is doing.

- **Name the server after its VM.** Then every tool call shows which mill it goes to, like `mcp__mill-runner__status`. For the sandbox, add another server named `mill-trial`.
- **Don't install mill's plugin.** Its own server runs `mill` from the Mac's `PATH`. There is none, so that server fails in every session. Another server doesn't replace it, because the plugin's has its own name. The link gives a session the plugin's `mill` skill without it, and a `git pull` in the mill checkout updates it.
- **The sandbox is set up everywhere on the home Mac.** dotfiles' `claudeconfig.sh` registers `mill-trial` for every session on the home role and links the `mill`, `mill-lead` and `almanac-lead` skills, so skip the two commands above for it. `mill-runner` is set up by hand, and `--scope local` keeps it out of sessions in other repositories.
- **It can change runs.** mill goes by the user, and the wrapper runs as `mill`, so the session can also cancel and rerun runs, drain the worker and clean workspaces. The skill says to ask first. Nothing enforces that beyond the session's permission prompts.
- **Its answers come from a VM where a tricked model runs as the same user.** The skill has the session check GitHub and skift before it acts on one.

`Connected` only means that `mill mcp` started. Tool calls also need [the store](#mills-store) running.

If the server fails, run `scripts/mill-mcp mill-runner </dev/null` to see why. After a VM restart, reconnect it with `/mcp`.

To undo it, run `claude mcp remove mill-runner --scope local` and `rm ~/.claude/skills/mill`.

## Before mill can run

In this order. The ones marked **Josh** need his accounts. An agent can do the rest.

1. **Build the VM again**, for the store. On the Mac, from an up-to-date checkout of `main`:

   ```bash
   scripts/mill-vm-bootstrap
   scripts/mill-vm-bootstrap --verify
   ```

   Check: `mill's store: ok`, `workflows in mill's store: ok` and `no admin rights in Postgres: ok`, and no `FAIL`. Then run `orb restart mill-runner` and `--verify` again, which should say the same.
2. **Josh:** [one-time steps](#one-time-steps) 1 to 4, the 1Password token and the Claude login. Check: `--check-app` says `App permissions: ok`, and `--verify` has no `pending` but the ones for skift.
3. **[skift](#skift):** give the VM a tailnet node and an `agent` principal. It needs mill 0.4.0 and skift 0.6.0, and steps 5 to 7 wait for it. Check: `--verify` has no `pending`, and says `can't answer skift's gates: ok`.
4. **Josh:** [one-time steps](#one-time-steps) 5 to 7, which lock the repository and install the App. Check: `--try-app sb` says `reaches: technicalpickles/sb` and `token removed`.
5. **Josh decides, an agent can open the pull request:** opt `sb` in, with `fair_game = ["mill"]` in `tiers.toml`, and `untrusted_input = ["mill"]` too if mill may take security findings. [What that accepts](../mill-tick.md#what-it-doesnt-protect-against) comes first. Once it's merged, run `scripts/mill-vm-bootstrap`, because the tick reads the VM's checkout. Check: this prints `sb`'s entry with `fair_game`.

   ```bash
   orb -m mill-runner -u root grep -A 5 '"technicalpickles/sb"' /opt/brined-almanac/tiers.toml
   ```

6. **Run one tick by hand.** `sb` needs a node mill may take, such as one [labelled `mill-ready`](../mill-tick.md#ordinary-nodes). On the Mac, once Claude has been idle there, or the budget rule skips it:

   ```bash
   scripts/mill-start sb
   orb -m mill-runner -u root journalctl -u mill-tick@sb -f
   ```

   Check: the journal says `decision: take`, and then `mill run: waiting`, with a pull request open on `sb` and a gate in skift that asks about it.
7. **Install the Mac's starter,** as in [Starting a tick from the Mac](#starting-a-tick-from-the-mac). Check: after 30 minutes, its log has a line that says it asked systemd to start the tick.

### skift

mill claims its node from skift, and the tick reads the backlog there. skift asks for no password: it knows a caller by its tailnet node, and every process in the VM is that caller. No firewall rule can tell mill from its model, because they run as one account. So the principal the VM's node is bound to decides what the model could do there.

**That has to be a principal of kind `agent`.** skift doesn't let an agent answer a gate, or place or lift a hold. A `user` principal may do all of that, even one made only for mill, so never bind the VM's node to one, and never to a person's.

**What it needs:** mill 0.4.0 in the VM and skift 0.6.0 on the server. skift has made `agent` principals since 0.5.4, but until 0.6.0 it refuses their usage reports, and mill sends one after every step. mill 0.3.0 can't work as an agent at all. Upgrade mill before the server: an older mill can't finish a node whose gate you turned down on skift 0.6.0. `mill/vm/mise.toml` pins both, and the bootstrap changes nothing until both releases are out.

**How the VM reaches it:**

- **The tailnet.** The VM has its own node, tagged `tag:mill`. The tailnet's access rules let that tag reach skift's port 80 and nothing else, and let nothing reach it.
- **The firewall.** One line in `/etc/nftables.d/skift.nft`, for one account, address and port, through `tailscale0` only. That last part matters: by any other way out, skift would see the Mac's node, which is a person's. If tailscaled stops, mill can't reach skift at all.
- **The address.** `/etc/mill-tick/skift.env` holds skift's tailnet address, not its name, because the VM doesn't use Tailscale's DNS.

The bootstrap sets up all three from the auth key below, and finds the address itself.

#### Connecting it

1. **Josh: put `tag:mill` in the tailnet's policy.** Merge the change that adds the tag, its one grant and its tests. The key in the next step can't have the tag before that.
2. **Josh: make an auth key.** In the Tailscale admin console, go to Settings, Keys, Generate auth key. Reusable off, Ephemeral off, expiration 1 day, Tags on with `tag:mill`. The key shows once.
3. **Josh: put it on the VM,** the way the service account token went. On the Mac, open a root shell in the VM:

   ```bash
   orb -m mill-runner -u root bash
   ```

   Paste this line as it is and press return, then paste the key at the prompt and press return. Type `exit` after it says `saved`.

   ```bash
   umask 077; read -rs -p 'tailscale auth key: ' k && printf '%s\n' "$k" >/etc/mill-token/tailscale-authkey && unset k && echo saved
   ```

4. **Join.** On the Mac, from an up-to-date checkout of `main`. It uses the key once and removes it.

   ```bash
   scripts/mill-vm-bootstrap
   orb -m mill-runner -u root tailscale status --json | jq -r .Self.ID
   ```

   Check: the first says `joined: the tailnet, as tag:mill` and installs `skift.nft` and `skift.env`. The second prints the node's stable id, for the next step.
5. **Josh, or an agent he tells to: make the principal.** This grants access. On skift's host, inside skift's container, where `DATABASE_URL` is set:

   ```bash
   skift admin bootstrap --kind agent --tailscale-node <stable id> 65533 <organization>
   ```

   - **Check the command before you run it.** skift has no command that unbinds a node, so a node bound to the wrong principal means logging the VM's node out and starting again at step 2.
   - `65533` is only a label, for a uid no person and no other worker has on that server. The organization has to exist already.
   - It prints the principal. Check that it says `"kind":"agent"` and has the VM's node under `identities`. Running it again changes nothing.
6. **Check it all.**

   ```bash
   scripts/mill-vm-bootstrap --verify
   ```

   These lines should all say `ok`: `firewall`, `firewall exceptions`, `tailnet node`, `tailnet settings`, `no tailnet machine but skift`, `skift address`, `reads skift` and `can't answer skift's gates`. For the last one it sends skift a patch that files a gate, answers it, and then fails on purpose. skift refuses an agent at the answer, and keeps none of it either way.
7. **Check that nothing else leads to skift.** With tailscaled stopped, the first command below should fail, and `--verify` should pass again after the second. Then run `orb restart mill-runner` and `--verify` once more.

   ```bash
   orb -m mill-runner -u root sh -c 'systemctl stop tailscaled; . /etc/mill-tick/skift.env; runuser -u mill -- curl -sS --max-time 5 "$SKIFT_ADDRESS/healthz"'
   orb -m mill-runner -u root systemctl start tailscaled
   ```

| `--verify` or the bootstrap says | Fix |
|---|---|
| `the auth key gave the VM's node the tags [...]` | The key was made without the tag. The node is logged out again. Start at step 2. |
| `reads skift: FAIL ... unauthenticated` | The node isn't bound to a principal. Step 5. |
| `FAIL skift takes this VM for a person` | The node is bound to a `user`. Cut it off now, as below, then start at step 2. |
| `pending: skift, because the tailnet shows []` | The policy has no grant from `tag:mill` to `tag:skift`. Step 1. |
| `reads skift: FAIL` with a connection error, after skift moved to a new node | Run the bootstrap again. It finds the new address. |

**To cut mill off from skift,** remove the VM's machine in the Tailscale admin console, or run `orb -m mill-runner -u root tailscale logout`.

## What this doesn't protect against

There's no sandbox inside the VM, by choice. Everything `mill` can do, a tricked model can do.

**With the token, while a run lasts:**

- It can read the token and use it directly, for up to an hour each, for anything the App's permissions allow on that one repository. A tick running on a second repository would put its token in reach too. Pull requests write covers opening, commenting on, closing and merging them. Contents write covers more than pushing a branch: tags and releases too. GitHub has no narrower permission for a push.
- So before you install the App on any repository, check what a push, a tag, a release and a merge set off there, and what asks a person first. [Giving mill a repository](#giving-mill-a-repository) covers the merge, version tags and publishing.
- It can push to any open pull request branch, a release pull request included, and retitle it. Check a release pull request's title and files before you merge it.
- It can open a pull request that lies. The branch's code also runs in that repository's CI, with whatever secrets its workflows give a branch. It can't change the workflows themselves.
- A copy of the token sent elsewhere works until the run ends, or for an hour at most if the unit crashed.

**With what's in `mill`'s home:**

- The Claude login. The model can read it and use it from anywhere until you log it out at claude.ai.
- The signing key. A signature from it says "made by user `mill` in this VM", not "made by mill".
- mill's store. The model can change the history of runs, and the workflow that a later run follows. `--verify` fails when the store's workflows aren't the repository's, by name. It doesn't compare their steps.
- Files that outlive a run. Shell startup files, Claude's settings, caches and mill's own state can be set to change the next run of mill. They can't change the tick's decision: the unit gives the tick `HOME=/`, so neither it nor `budget-check` or `skift` loads anything from `mill`'s home, and a tick that refuses hands nothing to code `mill` planted. The tick's log is `mill`'s, though, so the model can reset the count of a node's bad runs, or hold the lock so that no tick runs. If in doubt, rebuild: `orb delete mill-runner`, run the bootstrap, and redo steps 2 and 4, and [skift](#connecting-it) from step 2, with another uid.

**Over the network:**

- Anything on the public internet. It can send out whatever it can read, and fetch whatever it likes.
- Something at home that's reachable from the internet stays reachable.
- Once [skift](#skift) is open, every process in the VM is mill's principal there. The model can read the whole backlog, and do what an `agent` principal may, such as claim other nodes and file new ones.
- DNS goes through OrbStack, so the VM can look up the names of other VMs. It can't reach them.

**Below the VM:**

- All OrbStack machines and Docker containers share one Linux kernel. A kernel bug that gives root here reaches them too, farmhand's VM and the prod containers included. This isn't as strong as a separate computer.
- Root in the VM can read the 1Password token, and with it the App's key. It can also turn off the firewall. A bug in sudo, systemd or the token scripts would do.
- CPU, memory and disk have no limits, so a runaway build can starve the Mac. `orb config set machine.mill-runner.memory_mib 8192` sets one.
- The firewall lists OrbStack's addresses as they are in 2.2.5. Run `--verify` after an OrbStack update.

**Supply chain:** the bootstrap trusts Ubuntu, 1Password, mise, Tailscale and Anthropic's installer, and a build of the repository runs its dependencies' install scripts as `mill`.
