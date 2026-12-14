# Can farmhand work a report with no network and no credentials?

Yes. On 2026-12-13 one real farmhand report was worked on the almanac-runner VM by a model whose only tools ran in a rootless Podman container with `--network=none` and no credentials. Code checked the comment, and the post was a dry run to a local file. Nothing was posted.

I recommend that farmhand works every report this way, and that it pushes no code from a report until it does. That is the answer proposed for the [open question](../open-questions.md#is-comment-only-enough-for-farmhand-on-untrusted-input) about untrusted input (brined-almanac#70). This note is the result of the spike, brined-almanac#105.

## What ran

The run followed upstream's [ADR 1](https://github.com/steading-ai/almanac/blob/main/docs/adrs/0001-agent-sandbox.md). It had three steps, each its own process.

| Step | Who chooses the commands | Network | Credentials |
|---|---|---|---|
| Fetch | a script, no model | yes | GitHub App token |
| Work: the `claude` process | it has no tools of its own | yes, to call the model API | Claude token |
| Work: every tool call | the model | none | none |
| Check and post | a script, no model | a real post needs GitHub; this dry run used none | a real post needs the GitHub token; this dry run had none |

The report had been worked before, so there was an earlier comment to compare with. The fetch step left that comment out of what the model saw. The fix had since merged, and the model could read that pull request. So this tested the plumbing more than the model's judgment.

I ran the case twice with `claude-sonnet-5-5`, 4 turns and about $0.05 each time. Both runs named the right file, cause and pull request. Both recommended a hold, because the tool had not been called since the fix merged. In the second run the work step took 15 seconds and the fetch before it took 6.

### Where the model credential was

The model call and the tool calls are different things. The `claude` process ran on the VM as the `runner` user and called the model API from there, so it needed the network and the Claude token. It started with `--tools ""`. Its environment held the token, `PATH`, `HOME`, `PWD` and three settings.

A script read the token from 1Password the way `scripts/farmhand-run` does, then dropped its vault access. In the first run it passed the token on in the environment, and `conmon`, the Podman process that watches the container, inherited it. The container could not read it, but a process that close to hostile commands should not hold it. In the second run the token went over stdin. After that, only `claude` and the two processes that record its output held it. None of them had a GitHub token or vault access.

### What the isolation tests showed

The same probe ran through the model's own tool path, inside a live run's container, and outside the sandbox as a control.

| Check | In the sandbox | Outside, as `runner` |
|---|---|---|
| Connect to the model API, GitHub and a public address | all failed | all connected |
| Read the runner's vault token, env file, Claude config and transcripts | not there | all readable |
| Connect to the local endpoint that serves the tools | refused | connected |
| Find a credential in the environment of a visible process | none | found in the running `claude` process |

Scripted calls to the built-in `Bash`, `Read` and `WebFetch` tools all returned "No such tool available".

I also scripted a stand-in model that obeyed an injected instruction. It tried to read the vault token, send data out, push a branch, and write a comment with an image on another host. The first three failed in the sandbox, and the check refused the comment.

## 1. Can everything be fetched up front?

Yes, for what one report needs, as long as the fetch step takes everything instead of guessing.

The fetch script has no model in it. It read the report and parsed the tool name out of the body with a strict pattern. Then it fetched the open and closed reports, the merged pull requests that mention the tool, the recent commits, the tool's calls from the transcripts, and the source of `main`. That was about 2 MB.

Past runs show where guessing fails. I read the logs of the four earlier runs that worked a report through. Two of them read a second repository, because a tool in one repository can fail on config in another. The other two searched for a second term. This bundle would have missed those reads. Taking everything is cheap enough to avoid guessing:

- Call tables for all 86 tools in the transcripts took 18 seconds and came to 0.5 MB.
- Every merged pull request of both fair-game repositories, without diffs, is about 0.6 MB.

Three things change for the real fetch step:

- Its GitHub token should be read-only. Today's is minted with write access to issues.
- It needs to read both repositories. A tick's token covers one.
- A run that finds something missing has to say so in `skill_gaps`, because it can't go and look. Both runs named the same gap, whether the fix is deployed.

## 2. Does farmhand have to become a Rust binary?

No. It can stay a shell script that calls one small Rust program for the work step.

The `sandbox` crate is a library with no command of its own, so a shell script can't call it directly. Upstream's `claude` crate already joins the sandbox, the tools and the `claude` process. A program of about 80 lines around the two was enough, pinned to the almanac commit this repository already builds against. It worked with Podman 4.9 from Ubuntu 24.04 and with the Claude token. With a scripted model, it also worked from a systemd user unit, which is how farmhand's timers run.

The two crates leave three things to farmhand:

- **Record the model's answers.** The crate keeps only the final text. A wrapper around `claude` saved the full stream, which the [worker contract](../workflows.md#the-worker-contract) asks for.
- **Keep the token out of the environment.** The crate starts Podman with its own environment, so pass the token over stdin. Clearing that environment in the crate is a small upstream change I should make.
- **Pass the source as a checkout, not a file.** Files the model unpacks count as its changes. In the first run that put the whole repository in the result and added two minutes.

The VM has no Rust toolchain, so the program has to be built elsewhere and installed by digest. That is the main new cost.

The Go rewrite of almanac has the same sandbox, but its version refuses a session that doesn't come from a recorded workflow run. When this repository finishes its move to Go, either upstream allows a standalone session or farmhand gets its own loop on the Go sandbox package.

## 3. What does the poster check?

The poster trusts nothing the model wrote. The repository and issue number come from the fetch step. A refusal names the rule. The check passed the second run's comment and refused 23 hostile versions of it, plus a session that had failed.

- **One file.** The run changed exactly `out/comment.md`. It is under 20 KB of plain text with no control, zero-width or direction-changing characters.
- **No way to send data out.** No images, no HTML, and no links except to the report's own repository. GitHub fetches an image when someone views the comment, so an image address can carry private text out even when the sandbox has no network. No mentions, and no references to other repositories.
- **No credential.** Nothing shaped like a key, and not the poster's own token.
- **Nothing to paste.** The spike reused the rules `scripts/almanac-gh` had that day: no shell blocks, no `gh` commands, and close commands generated only from the case block. [#104](https://github.com/technicalpickles/brined-almanac/pull/104) replaces those rules with `scripts/almanac-close`, so the real poster doesn't need them.
- **A case block that matches the facts.** Every key is present, verdicts and layers come from the fixed lists, and the fingerprint equals the report's. Issues must be among the open reports that were fetched, and pull requests among the merged ones. A `fixed` verdict needs one.

It does not check whether the comment is true. The second run's comment passed with a muddled failure count, and it missed that one of the failures had a different cause. An injected instruction could still produce a well-formed comment that is wrong. I read each comment and decide, and that stays necessary.

The case block has no way to say "fixed, wait for more calls". Both runs wrote a hold on a pull request that had already merged. The vocabulary needs that option.

## What is still exposed

The `claude` process reads hostile text on the VM as `runner`, the user that owns the vault token. It has no tool that reaches that file, so an attack needs a bug in the CLI itself. The fix is a second Linux user for the work step, which receives the Claude token and can read none of `runner`'s files. I have not tested that.

## What carries over to mill

This part comes from reading [mill's sandbox doc](https://github.com/steading-ai/mill/blob/main/docs/sandbox.md), not from running mill.

- **Carries over:** the fetch step, the list of what it fetches, the prompt, the poster's checks, and the isolation probe. None of them depend on how the sandbox is made.
- **Does not carry over:** the Rust program and the Podman container. mill runs each job in a systemd-nspawn machine.
- **mill does better:** the model credential. Its gateway holds the token in a separate process, so even `claude` never sees it.
- **mill lacks:** a run with no network. Its session runs inside the machine, and the machine's proxy has no allowlist. To meet the untrusted-input clause, it needs a mode where the machine reaches the model gateway and nothing else.

## Recommendation for brined-almanac#70

Choose the step with no network and no credentials, and run the whole case in it, not only the reading.

1. Build the three steps into `scripts/farmhand-run`: fetch, work, post. Give the work step its own Linux user.
2. Work every report this way. Don't depend on the `untrusted-input` label, because older reports never got it.
3. Until that ships, keep farmhand to comments. Write that into the worker contract as an exception that ends when the three steps ship.
4. Push no code from a report before then. Afterwards, a code change can come out of the sandbox the same way and go through upstream's patch rules.

Don't choose refusal. Every report farmhand works quotes transcript text, so refusing them would leave it with nothing to do.

## What was not tested

- More than one case, or a case whose fix had not merged.
- A real model given an injected instruction. The test used a scripted one.
- A real post, or a run started by farmhand's timer.
- A code change built and tested in the sandbox.
