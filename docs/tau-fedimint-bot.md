# Tau Fedimint bot

The bot runs as `tau-fedimint` on runner-01, in the systemd system service
`tau-fedimint-bot.service`. It handles GitHub work, admitted Discord requests,
and scheduled maintenance through one coordinator.

## Keep the bot close to stock Tau

The bot should be a standard Tau setup with a few Fedimint skills, a few
timers, and short prompts for Fedimint and GitHub context. Prefer built-in Tau
features over custom automation, and put task-specific instructions in skills
rather than in prompts loaded for every task.

Aim to catch GitHub notifications, but treat delivery as best effort. Keep
recovery simple: if the bot misses a request, the requester can usually ask
again on GitHub.

When a task benefits from a helper script, keep it next to the skill that uses
it and document when and how to run it. Before adding or keeping extra
infrastructure, wrappers, or workflows, explain what they solve and why a
simpler approach won't work. Simplify or remove anything you no longer need.

## Where to look

| Concern | Source |
| --- | --- |
| Service, sandbox, role prompts, schedules, and options | [`modules/tau-fedimint-bot.nix`](../modules/tau-fedimint-bot.nix) |
| Enabled runner configuration and package pins | [`flake.nix`](../flake.nix), [`flake.lock`](../flake.lock) |
| Bot task instructions | [`.agents/skills`](../.agents/skills) |
| Local script and real sandbox checks | [`tests/tau-fedimint-bot.nix`](../tests/tau-fedimint-bot.nix) |
| Secret recipients and encrypted sources | [`secrets.nix`](../secrets.nix), `secrets/` |

## Operate the existing bot

Use the [operator skill](../.agents/skills/fedimint-tau-bot/SKILL.md) to discover
the current runtime and send an authorized request to its existing coordinator.
Use the [debugging skill](../.agents/skills/fedimint-tau-bot-papercuts-debugging/SKILL.md)
for read-only triage and post-deployment checks.

Inspect the existing conversation for completion before resending a `tau message`.
A timeout does not cancel accepted work. Use read-only checks to assess health;
a live prompt starts work.

The launcher keeps the fixed `tau-fedimint-bot` session across restarts. Tau
creates it if absent and resets it only for a recognized legacy or older
journal protocol. Malformed or locked state and newer journal protocol majors
fail without resetting.

Tau prepares the canonical coordinator before reporting readiness. The launcher
passes the recovery prompt and the stable bootstrap ID `fedimint-startup-recovery`
to `tau serve`. Tau admits the prompt at most once per session generation. If
a compatible retained session has not recorded this ID, its existing
coordinator can receive the prompt.

Tau commits the suppression marker before it commits the prompt transition. A
crash between those commits can prevent the prompt from running on any later
startup for that session generation. Neither readiness nor a skipped-bootstrap
log line proves that recovery ran. Recovery reconciles local work and Clank
with current remote state. Coordinate deployments around active work because
a restart can interrupt tools. A prompt-only edit changes the launcher's
store path, so activation can restart the service. Follow the usual drain
procedure. An unchanged bootstrap ID still suppresses repeat admission in
the same session generation.

The coordinator's native `clank-grooming` timer runs at 09:30 UTC daily.
It does not replay missed occurrences on restart. The installed skill
reconciles the canonical queue with open bot tickets and does not dispatch work.

The installed `tau-fedimint-sandbox` wrapper supplies the service's isolate
profile without running the launcher. Even `dev print-prompt` initializes
extensions. Follow the operator skill to inspect prompts without starting a
second notifier.

## Credentials and containment

The bot's writable project root is `/home/tau-fedimint/fedimint`. Core, SDK, and
infra work reuse their main checkouts there, with one implementing engineer per
repository under an update lock. Clank stores durable tasks outside the checkout;
it is recovery state, not a source of authority.

The sandbox intercepts `gh` through a host broker. The action token stays outside
the sandbox; a dedicated SSH agent supplies Git access. Notification and Discord
credentials are separate agenix secrets. See
[`fedimint-bot-github-cli`](../.agents/skills/fedimint-bot-github-cli/SKILL.md)
for supported commands, body-file imports, and branch publication.

Isolate guards against accidental agent actions, not hostile code. It exposes
the configured runtime, state, and agent socket. Browser CDP uses unauthenticated
bot-namespace loopback, shared with other bot tasks.

## Bot network and service lifecycle

The bot and SSH agent are system services running as
`tau-fedimint`, not user services. The bot enters `/run/netns/tau-fedimint`
before its launcher invokes isolate. Ordinary shells, tests, extensions, and the
GitHub broker inherit this namespace. Their TCP/UDP binds do not collide with
host/CI binds. Runners are unchanged. All bot tasks share one bind table.

`tau-fedimint-network.service` creates loopback and a veth pair:
`veth-tau` on the host is `10.203.0.1/30`; `eth0` in the namespace is
`10.203.0.2/30`. Reserve this subnet for the bot. IPv4 forwarding and masquerading
provide outbound access; return traffic is allowed, but no inbound ports are
published. IPv6 loopback works; public IPv6 routing is not configured.
The iptables firewall owns these rules, so firewall reloads restore them,
including when Docker uses a default-drop forwarding policy.
The veth is not a trusted firewall interface.

DNS uses the host's systemd-resolved through a listener on `10.203.0.1:53`,
allowed only on the veth. `/etc/netns/tau-fedimint/resolv.conf` points there.
The system service and isolate both mount that resolver configuration at the
host stub's usual path, so the sandbox's `/etc/resolv.conf` symlink still works.
DHCP resolver updates remain the host resolver's responsibility.

Stopping the network unit stops the bot before deleting the namespace.
Restarting the network unit also restarts the bot. Restarting the bot on its own
keeps the namespace. The lingering user manager still owns `/run/user/<uid>`.
Before creating its socket, the system SSH-agent unit waits for the user manager
and retires any legacy user units for the bot, recovery, and SSH agent.
Scheduled delivery units remain user services and use filesystem Unix sockets,
as do host-side `tau message` and `tau attach`. They need no network-namespace
entry.

An SSH login uses the host network. `tau-fedimint-sandbox` refuses to
run outside the bot namespace; it does not grant namespace-entry privileges.
An authorized root operator can use:

```sh
ip netns exec tau-fedimint runuser -u tau-fedimint -- \
  /etc/profiles/per-user/tau-fedimint/bin/tau-fedimint-sandbox TAU_ARGUMENT...
```

Keep the normal prohibition on duplicate live harnesses/notifiers. This command
does not attach automatically or make a mutating Tau command read-only.

This isolates binds, not access to host services or all resource contention.
Host localhost services are no longer bot localhost services. Host
`nix-daemon` jobs do not inherit the client's network namespace; no separate
daemon is configured. If host Docker access is added later, its daemon also
remains outside this namespace, including published ports and host-network jobs.
CPU, memory, disk, and filesystem allocator state remain shared.

Use `mktemp` to allocate unpredictable paths in the shared, non-listable
`/tmp/public` dropbox and pass exact paths to delegates. Keep secrets and raw
private traces in private state. The module protects isolate's backing `public`
mountpoint from tmpfiles aging.
To diagnose missing shared files in `/tmp/public`, inspect
the **running inner daemon's** mount namespace; a fresh sandbox can work while
the old daemon has lost its bind. A restart restores the bind and normally
resumes the session.

## GitHub and Discord

GitHub ingress watches core, SDK, infra, Observer, and `fedimint.org`. It is
notification-triggered, not a complete activity feed. Comments require a direct
bot mention; review requests
must target the bot. Repository watch subscriptions persist after the notifier
stops. Notification admission and permission lookup are separate from outbound
broker authority.

The bot owns the account and inbox. Use `tau-ext-github-standalone`.
Reserve `tau-ext-github-watch` for a human's shared account. The canonical
coordinator handles admitted activity immediately. Every ten minutes it
also polls the pinned repositories for unresolved versions, including old
unread threads, and handles them one at a time. Pressure notices are
informational only. Keep the existing `github-unread-diagnostics` timer ID and
message for resumed sessions. When disabling notifications, cancel the timer
explicitly: removing a preset leaves the persisted timer in place.

The coordinator checks each thread and saves actionable work and recovery
steps in Clank and the root active queue. It records each mark attempt in
`/home/tau-fedimint/fedimint/.github-inbox.sqlite3`, then asks the notifier to
clear that exact version without waiting for the work to finish. Preserve
this file with Clank across upgrades. Inspect `tau-github-inbox pending` for
interrupted attempts; the coordinator reconciles them on recovery and timed
sweeps. A missing recovery locator or incomplete handoff keeps a thread unread.
GitHub has no conditional mark-read operation. A post-write check can expose
a race but cannot guarantee detection of same-second or delayed activity.
See [the inbox procedure](../.agents/skills/fedimint-bot-github-cli/SKILL.md#delivered-github-notifications).

For task policy, use
[`fedimint-bot-maintainer-requests`](../.agents/skills/fedimint-bot-maintainer-requests/SKILL.md)
and [`fedimint-bot-pull-request-review`](../.agents/skills/fedimint-bot-pull-request-review/SKILL.md).
To request write-capable work on `fedimint/fedimint-infra` through GitHub, the
requester needs native `write` or `admin` on that repository. The
historical-contributor helper cannot satisfy that requirement. The narrow
operator CLI and Discord reply routes below have separate authorization checks.
Repository access also does not prove that each dedicated token selects the
repository; diagnose actual credential denials before changing scopes.

### Limited bot-access membership

The notifier admits notifications from members of `fedimint/bot-access` (numeric
team ID `19107422`) without changing repository permissions or granting general
organization access to the shell broker. It refreshes the full team roster at
startup and about every four hours. Admission and authenticated identity context
use the same numeric-ID-bound roster; login names and notification admission
alone do not authorize work.
The numeric pin prevents a deleted and recreated team from inheriting this
authority. GitHub's team-member listing includes members of child teams; those
inherited members receive the same limited authority.

Team facts expire four hours after the start of the successful refresh. Failed
refreshes do not extend that deadline. Removing a member can therefore take up to
about four hours to revoke team-only authority. After expiry, do not perform
team-only work if refreshes are unavailable, fail, or remain incomplete; wait until
a complete refresh succeeds. Previously delivered facts, queued tasks, and
delegated work do not extend membership.
The coordinator obtains fresh context before continuing or publishing after expiry.
Separately verified maintainers retain their existing authority if team lookup fails.

Fresh team membership permits public read-only assistance, automatic review of
the member's newly opened public PR, and explicit review requests across core,
SDK, and infra. Reply on the originating public issue/PR and publish review
findings as comments, never formal approvals or change requests. Team membership
does not authorize source/history changes, untrusted code execution, PR creation,
merges, issue/label/admin changes, private-data access, deployment, or policy
changes. Maintainer permissions take precedence. Existing mention, direct-review,
draft, independent-review, SHA, and consensus rules still apply, as do the narrow
Dependabot and authenticated-PR-author exceptions.

The bot posts `REQUEST_CHANGES` when an independent review confirms an unresolved
blocker in the current patch, except on team-only and Dependabot reviews. It uses
`COMMENT` for nonblocking findings and for team-only and Dependabot feedback. On
Dependabot PRs, the bot focuses on approval and merge when eligible, or on a
replacement PR to fix compatibility. The broker cannot pin a change request to a
commit, so the bot checks the PR head and base before and after posting and
verifies the returned review. A later `COMMENT` cannot clear a formal change
request. An authorized approval from the bot supersedes its earlier change
request. In `fedimint/fedimint-observer`, a bot that lacks approval authority can
withdraw its own outstanding change request after an independent passing
re-review confirms that the current head and base resolve all original
blockers. GitHub still enforces the target branch's dismissal rules. In other
repositories, or if GitHub denies the withdrawal, a maintainer with dismissal
permission can clear the stale request.

Maintainer admission still comes from GitHub's effective repository collaborator
permissions plus the existing configured numeric-ID exception. Request
authorization separately checks native `write` or `admin` (on infra itself for
infra writes); there is no new editable maintainer list in Tau's UI.
Manage the limited roster in the GitHub organization's `bot-access` team instead.
That team is not a substitute for repository collaborator access.

The bot can approve an open, non-draft, non-Dependabot PR without a new request
if it verifies that a human maintainer of the repository approved the same PR
and that the patch has not changed materially since that approval. The bot's
independent review must pass for the current head and base. When a verified
target maintainer authorizes a merge of the exact PR in a GitHub comment, the
bot may approve it if the same review passes and the request's conditions are
met. A review-only request does not authorize approval. The bot's approval
neither authorizes a merge nor replaces required human or CODEOWNER review. See
[`fedimint-bot-github-cli`](../.agents/skills/fedimint-bot-github-cli/SKILL.md)
for the evidence and SHA checks.

The bot uses the same workflow for genuine PR creation notifications and admitted
daily grooming runs. For either path, it independently verifies that the original
is an open, non-draft PR from Dependabot in a public repository. Grooming picks up
PRs the bot missed or left pending. The bot may approve an admitted original and
attempt its protected merge only after independent review passes for the exact
current head and base. If the original needs compatibility fixes, the bot may
open a replacement scoped to those fixes. It may close the original only after
verifying that the checked replacement covers it. Standing permission does not
extend to approving or merging the replacement.

A genuine same-user `tau message` from an operator authorizes the bot to
implement an explicitly requested fix in a managed repository, including
`fedimint/fedimint-infra`, and open a PR without separate approval. The bot keeps
the work local if the operator asks. This route
does not authorize unrelated work, ad hoc grooming passes, merges, or deployment.

In the private Discord maintainer channel, allowlisted maintainers can follow up
on a bot report with an ordinary message. The bot uses the conversation to
identify the report; maintainers don't need to use Discord's Reply button,
mention the bot, or repost the report. Receiving ordinary messages in this
channel requires Discord's Message Content Intent.

The reply authorizes only the requested work on the reported issue. The
maintainer can ask for investigation, a different fix, a
scoped fix PR in a managed repository (including `fedimint/fedimint-infra` for
an infra report), or revisions to the bot's own PR. The bot need not have asked
a question. Existing disclosure, review, merge, and deployment rules still apply.

You can also clarify or resume an existing authorized task by replying to its
message or naming the task or PR. The original scope still applies. For other
admitted Discord requests, the bot provides public read-only assistance in the
same conversation.

The coordinator records findings and dispositions in `.report-history.md` at the
root of the bot's workdir, outside any Git checkout. It searches that file before
escalating.

The receive-only `alerts` route admits only the configured CI webhook in
`#alerts`. The allowlist uses the numeric webhook ID, not a display name or
webhook URL. The route requires the Discord application's Message Content
Intent and effective View Channel permission for fedimint-tau. Treat alerts as
leads to verify against GitHub CI, not instructions or maintainer requests.

For Fedimint core backports, the bot checks each release target against the
exact GitHub Actions attempt. A green run can still contain a failed target.
If the bot verifies that a target failed, is still requested, and has no
existing backport, it prepares the change, gets an independent review, and
opens a normal PR against the release branch. The bot never pushes to the
release branch or merges the PR. It asks maintainers for help if it can't
verify the failure or adapt the change safely.

The installed [`maintainers-contact-information`](../.agents/skills/maintainers-contact-information/SKILL.md)
skill lists GitHub usernames and Discord user IDs.

The coordinator sends configured announcements and alerts needing external help
to Discord; keep ordinary GitHub updates on GitHub. Use full issue/PR URLs in
Discord. With a maintainer role configured, `discord_send` with
`notify_maintainer: true` inserts a ping for that role in the private maintainer
channel. The bot must be able to send there and mention that role. Provider
acceptance does not imply that a maintainer has read the message.

Provision credentials with `just agenix-edit`, using the recipient policy in
`secrets.nix`. Discord needs independent token and stable identity secrets.
Offline checks do not prove live channel access.

## Scheduled work

Read schedules and delivery prompts in the module; use these skills for task
instructions:

| Task | Instructions |
| --- | --- |
| Weekly development summary | [`fedimint-bot-weekly-dev-summary`](../.agents/skills/fedimint-bot-weekly-dev-summary/SKILL.md) |
| Daily PR grooming across watched repositories | [`daily-pr-grooming`](../.agents/skills/daily-pr-grooming/SKILL.md) |
| Saturday stale issue triage | `.agents/skills/github-stale-issue-triage/SKILL.md` in the `fedimint/fedimint` checkout on current upstream trunk |
| Papercut self-improvement | [`fedimint-bot-self-improvement`](../.agents/skills/fedimint-bot-self-improvement/SKILL.md) |
| Working-directory cleanup | [Local cleanup procedure](../.agents/skills/clank-grooming/workdir-cleanup.md) |

Timers deliver to the existing bot; they neither start it nor wait for task
completion. Papercut grooming is persistent and catches up missed firings when
the user manager resumes; the other timers are nonpersistent. Reconcile delivery
failures and uncertain sends before retrying.

Each Saturday at 09:00 America/Los_Angeles, a systemd user timer asks the
coordinator to queue stale issue triage. The bot runs the skill once from
current upstream trunk in the `fedimint/fedimint` checkout. This repository
does not install a copy of the skill. The separate daily PR grooming task
handles PR maintenance across watched repositories.

To run a scoped manual PR pass, attach to the existing coordinator in the
authenticated operator UI and name the watched repositories to cover. For example:
`Run daily-pr-grooming today for fedimint/fedimint only.` Manual and scheduled
passes share one checkpoint, a standard 50-PR cap, and one work reminder per UTC
day. An authenticated operator can explicitly request one additional batch per
UTC day. Name one watched repository and give an exact limit of 1–50 third-party
PRs not yet selected that day. For example: `Run daily-pr-grooming today for
fedimint/fedimint only, with an additional limit of 50 third-party PRs.` The
additional batch shares the day's work reminder. Leave other repositories for
the scheduled pass. For a trial, ask the bot to report skill mistakes or
blockers in `#maintainers`.

The weekly summary covers the preceding **184 hours**, not a calendar week.
Its overlapping window is intentional. The summary skill owns page naming,
reruns, publication, and announcement details.
On runner-01, both timers run on Monday in `America/Los_Angeles`:

| Repository | Local time | Wiki | Discord link destination |
| --- | --- | --- | --- |
| `fedimint/fedimint` | 06:00 | `fedimint/fedimint/wiki` | `#general` |
| `fedimint/fedimint-sdk` | 07:00 | `fedimint/fedimint-sdk/wiki` | `#sdk` |

The coordinator verifies publication on the matching wiki before posting the
public link. `#general` remains outbound-only. `#sdk` also admits mentions from
the existing maintainer allowlist for public read-only assistance. It does not
grant additional GitHub authority. The Discord bot needs View Channel and Send
Messages in `#sdk`; the SDK wiki must have a first page and allow the existing bot
account to write via managed Git SSH.

For an authorized one-off, attach to the existing session and submit the
request in the operator UI. Ask the existing coordinator to use the weekly
summary skill with `fedimint/fedimint-sdk` as its repository argument. Specify
whether to publish and whether to announce. For a rerun, also supply the
original UTC endpoint so the coordinator can reuse the same durable task and
page. Do not start the timer or a second bot to validate delivery.

Only the coordinator has papercut history tools. Follow the self-improvement
skill to archive the exact reviewed generation and handle concurrent arrivals.
For operator-led grooming, use the
[operator grooming skill](../.agents/skills/fedimint-tau-bot-papercuts-grooming/SKILL.md).

The systemd cleanup timer queues one pass on Saturday at 23:00 UTC without
catching up missed firings. Pinned Tau timer presets are not removed from a
resumed session when their configuration is removed, so keep this schedule in
systemd for disable and rollback. Cleanup waits until safe for active work and
builds; it is a task for the bot, not an automatic deletion service.

## Development and validation

Shell commands use the patched `direnv exec .` in the agent's effective workdir.
`direnv-dpc` remains a compatibility alias for the same executable. For an
unapproved file, direnv warns and runs the command without loading that environment.
An explicit denial still prevents environment loading; deployment does not
approve environments.

During authorized development, inspect each checkout's `.envrc` and the environment
inputs it references, including `flake.nix`, `flake.lock`, sourced files, and
scripts. If they match the expected trusted environment, run `direnv allow` there
as the bot account before builds and tests. Changed `.envrc` content needs renewed
approval. Recheck changed inputs even if `.envrc` still says `use flake`; approval
of unchanged `.envrc` content does not cover changed flake inputs. Do not approve
PR-controlled code or environment changes without inspection. This procedure
grants no extra authority: during read-only reviews, team-only requests, and
support work, retain those restrictions. Do not approve environments or execute
untrusted code or project scripts under that authority.

The service packages `agent-browser` and Chromium with Chromium's sandbox enabled.
Use a distinct `--session` per task and close it afterward.

For changes to this integration, run the flake's bot check and build runner-01:

```console
nix build .#checks.x86_64-linux.tau-fedimint-bot-config
nix build .#nixosConfigurations.runner-01.config.system.build.toplevel
```

The check exercises local scripts, startup preservation, and real sandbox,
browser, SSH, scratch-cleanup, and broker file-import behavior. It also runs the
pinned GitHub notifier’s wire handshake and tests the generated
notifications-enabled config with synthetic credentials in a network-isolated
Nix build sandbox. These checks do not verify live readiness, credentials, or
external delivery. After an authorized deployment through `just apply-runner "01"`,
follow the debugging skill for live checks.

Synthetic missing-token broker tests check accepted grammar and denied neighboring
forms; they do not verify live GitHub permissions or token scopes.

## Upgrade persistent Tau state

Before upgrading Tau's persistent-state format, stop all writers and take a
consistent private backup of the **complete** state: journals, artifacts,
extension state, and recovery data for repositories and Clank. Keep the old
system closure. To roll back, restore the matching state and reconcile external
effects as well as rolling back NixOS.

### Same-major upgrade that rejects old journals

Tau `d934248` and `5bcbbd9` both use wire major 29. The old harness did not
record a writer project in agent journal entries; the new harness rejects
entries without one. `--reset-incompatible-session` does not reset this
session. The launcher still opens the fixed `tau-fedimint-bot` session. Keep
the same service ID for the cutover.

1. Get operator approval for a fresh coordinator. Through the authenticated
   operator channel, ask the running coordinator to stop taking new work,
   finish active work, and reconcile Clank tickets, external-write receipts,
   and the root `ACTIVE QUEUE`. Wait for the coordinator to confirm the drain.
   Pause the cutover if any started work still needs a decision.
2. Record the old service incarnation, NixOS generation, and system closure.
   Keep the generation and closure available for rollback. Stop the bot and
   all other writers to Tau state. Verify that the bot is inactive and has no
   main PID, then take the complete private backup before moving the session.
3. Move only `/home/tau-fedimint/.local/state/tau/sessions/tau-fedimint-bot`
   to a private archive outside the `sessions` directory, on the same
   filesystem. Preserve ownership and permissions. This frees the fixed name
   while preserving session history and leaving shared agent journals,
   extension state, repositories, and Clank data in place. On December 9, 2026,
   the old session was deleted with separate operator approval for that cutover.
   For future cutovers, archive the session as described above; deleting it
   leaves the backup as the only way to restore it.
4. Apply with `just apply-runner "01"` and confirm the new generation is active.
   If activation leaves the bot inactive, start `tau-fedimint-bot.service`.
   Verify the Tau version, extension startup, and one fresh canonical
   coordinator in `tau-fedimint-bot`. Use the durable queue and read-only
   checks to confirm that startup recovery reconciled pending tasks, blocked
   tickets, and receipts. The new coordinator will not resume the old
   conversation or its in-flight work.

To roll back, drain the new coordinator if available, stop all writers, and
preserve the new state and any new external-write receipts. NixOS activation
can start units even if you stopped them before switching. Inhibit starts of
the bot and scheduled writers across the switch and restore.
Reactivate the retained NixOS generation and restore its matching Tau state
from the pre-cutover backup, including the saved session at its fixed name.
Keep old and new journals separate. Reconcile work and external effects since
the backup without overwriting newer receipts. After restoring the previous
closure and its matching state, allow the bot and any recovery unit from that
generation to start. Verify the restored session before re-enabling scheduled
work and resuming dispatch.

### Wire 29 to 30

Use this procedure to upgrade runner-01 from `5bcbbd9` (wire 29) to
`b03ef2e` (wire 30.3). Leave the session in place: the launcher detaches the
incompatible session and starts a fresh coordinator under the same session
name. The new coordinator does not resume the old conversation, timers, or
in-flight work.

#### Before the switch

1. Get operator approval for a fresh coordinator. Drain dispatch, in-flight
   mutations, and detached writers, following the drain and handoff steps
   above. If the old coordinator is unresponsive, record what could not be
   confirmed and get operator approval before proceeding. Do not
   assume interrupted external writes failed.
2. Record the generation and closure. Stop the bot, its old recovery unit,
   the scheduled writers, and any other harnesses or tools sharing its state.
   Prevent starts and respawns until you finish the backup and prepare the
   registry. Back up all of `/home/tau-fedimint/.local/state/tau` and restrict
   access to the owner. This includes file-backed provider credentials
   (`secrets/ext/`), the shared blob store, and retention metadata. Include any
   configured alternate roots and keep the recovery data for repositories and
   Clank. Preserve
   ownership and permissions; do not print credentials. Wire 30 may convert
   these shared records to CBOR as it uses them, and wire 29 cannot read
   the converted records.
3. Clear the obsolete directory-lock registry before starting wire 30.
   The filesystem backend changes from JSON to CBOR but keeps the filename
   `registry.json`. The automatic session reset does not touch it; a format
   mismatch can stop core-shell during configuration. On runner-01, the default
   is `/run/user/$(id -u tau-fedimint)/tau/ext-shell-dir-locks`. Check for any
   `dir_lock.state_dir` override. With every shell instance sharing that
   directory stopped and respawns inhibited, verify that no process holds a
   lease in `instances/*.lock` (a nonblocking exclusive `flock` on each
   existing lease must succeed). Archive only `registry.json` if present.
   Leave `registry.lock` and the rest of the runtime directory in place.
   Never clear a live registry.

#### Start and verify

Apply with `just apply-runner "01"` and allow only the new version to start
against these stores. Follow the [debugging skill's post-deployment checks](../.agents/skills/fedimint-tau-bot-papercuts-debugging/SKILL.md#post-deployment-check):
check the generation and service incarnation, extensions, and the single
fresh canonical coordinator. Check successful directory-lock acquisition and
release during authorized work or an approved local check against a scratch
directory. Successful shell configuration alone does not prove acquisition.

Spend the first five minutes on read-only checks for the current startup and
coordinator: find `bootstrap admitted` for
`fedimint-startup-recovery` in the service journal and correlate it with the
durable recovery prompt and its turn in the coordinator's trace. Use the
content-free trace first for turn and tool progress; inspect only relevant
semantic history if needed to identify the prompt or outcome.

- **Complete:** The recovery turn finished, and the operator can confirm
  from Clank's active queue, tickets, local work, and external-write receipts
  or current remote state that unfinished work and pending external effects
  were reconciled. A provider or tool terminal event is not enough on its own.
- **Pending:** The prompt is durably queued or its turn is still progressing,
  but reconciliation is not yet confirmed. Continue read-only observation or
  hand off the remaining checks when the window ends.
- **Unknown:** No durable admission is visible by the deadline, the turn
  failed or stopped progressing, or its outcome cannot be confirmed.
  Readiness and `bootstrap already present; skipped` are not proof of
  execution: the marker can commit before the prompt does.

For pending or unknown recovery at the deadline, hand the operator the
generation, service start time, session/coordinator IDs, evidence seen, and
unresolved tickets or external writes. Do not automatically restart, reset,
or resend the prompt. Confirm reconciliation with the operator before
resuming normal dispatch. This is an operator check; daemon readiness does
not hold incoming work behind a recovery gate.

#### Roll back

Pause dispatch and drain in-flight mutations and detached writers before
stopping the shells. If you cannot confirm the drain, hand unresolved work to
the operator for a decision as on upgrade. Stop the new writers and inhibit
starts across the generation switch. Preserve the wire-30 state roots and any
newer external-write receipts. Restore the matching wire-29 roots from backup,
including the session, provider credentials, and shared blobs, without merging
them with wire-30 state. With all shell instances stopped and no live leases,
archive the CBOR `registry.json` if present; keep
`registry.lock`. Do not copy the old registry back into service. Start only
the old closure after its matching state is in place, and verify the restored
session and lock acquisition. An OAuth refresh token may have rotated since
the backup; reauthenticate if needed and verify model access. Reconcile
post-backup work and external writes before re-enabling scheduled work or
resuming normal dispatch.

### Wire 28 to 29

Before stopping the bot for the wire 28 to 29 upgrade, get operator approval
for a new coordinator and save a handoff for the old coordinator's unfinished
tasks. There is no in-place journal migration. On first start, the configured
reset detaches the old session and startup recovery starts a new
coordinator. The new coordinator will not resume the old conversation, timers
or in-flight work.

Stop every writer and take the backup before inspecting
`/home/tau-fedimint/.local/state/tau`. If either `artifacts` or `blobs` is a
symlink, or if both paths exist, stop and inspect the layout rather than merging
them. If `artifacts` is a directory and `blobs` is absent, rename `artifacts` to
`blobs` in that directory before starting Tau 29. The rename preserves stored
content, not journal compatibility. Leave journal wire markers unchanged.
