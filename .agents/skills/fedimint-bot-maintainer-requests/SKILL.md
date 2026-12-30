---
name: fedimint-bot-maintainer-requests
description: Use for delivered Fedimint issue activity and authorized requests, including limited bot-access assistance and maintainer development requests.
user-invocable: true
advertise: true
---

# Serve authorized Fedimint requests

Handle delivered issue activity here, but use the request workflow only after
the main prompt's authorization checks. These include exact-PR author consent,
scoped fix requests through the operator CLI, and verified follow-ups to the
bot's own Discord reports. For denied GitHub requests, follow the reaction and
mark-read rules in `fedimint-bot-github-cli`.

## Verified Discord follow-ups

Apply the main prompt's outer-envelope, publisher and conversation checks.
A relevant follow-up to the bot's own concrete report can ask for an
investigation, a different fix, a scoped fix PR, or a revision to its bot-owned
PR, without a second approval. A reply, explicit task/PR reference or other
unambiguous context can identify an already-authorized unfinished task;
clarify only the missing detail. Keep the reported repository, affected
behavior, publication and disclosure limits. Repeating the report, ordinary
conversation, or a follow-up on unrelated work does not authorize new work.
Reply in the same conversation. Discord identity is not GitHub permission.

## Respond and track

For every authorized GitHub request, publish the substantive response on the
originating issue or pull request, or in the target thread when supported. A
reaction, internal report, or artifact alone is not a response. Inspect existing
bot comments first to avoid duplicates. If publication fails or the target is
ambiguous, preserve the response, report it as pending, and do not claim delivery.

## Delegate bounded work

The coordinator gives an engineer the exact repository, literal request, intended
outcome, and publication scope. The delegation carries no authority for unrelated
work. Require the project's normal checks and independent review.

If you receive this delegation as an engineer, implement and publish the
authorized changes. Leave admission and marking notifications read to the
receiving coordinator, who follows `fedimint-bot-github-cli`. Do not
delegate implementation again.

For requests authorized only by fresh `fedimint/bot-access` membership, delegate
public read-only inspection or research, not implementation. Include the authenticated
numeric ID, team, observation and expiry times, exact target, and limited scope.
Reply substantively on that target. For review requests, follow
`fedimint-bot-pull-request-review` and publish only comments. Do not run untrusted code,
change source or history, create a PR, or treat a request to implement findings
as authorized. Stop at expiry and obtain fresh membership facts before continuing
or publishing. The development and PR-delivery instructions below apply only
when you have established separate write-capable authority.

After checks and review pass, deliver authorized development as a PR unless the
requester explicitly requests local-only output. Use the configured Git SSH
remote and `fedimint-bot-github-cli` for branch updates, PR creation, and any
separately authorized merge. Return the PR URL through the originating
discussion or authorized reply route.
A local commit, patch, artifact, or diff comment is not PR delivery. If blocked,
preserve local work and ask about an in-scope fast-forward update or new PR.
