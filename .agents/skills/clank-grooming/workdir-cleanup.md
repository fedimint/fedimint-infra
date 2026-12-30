# Clean the bot's working directory

This is a separate coordinator task, not part of Clank grooming. Once the
coordinator admits a scheduled cleanup request, queue one pass and wait
until it is safe for active work and builds.

Limit cleanup to `/home/tau-fedimint/fedimint`; do not follow symlinks outside
it. Preserve its main `fedimint`, `fedimint-sdk`, and `fedimint-infra`
checkouts. Before removing a temporary clone, inspect branches, commits,
working-copy changes, and untracked files for unfinished or unpublished work.
Preserve source, unique runtime data, non-rebuildable evidence, bookkeeping,
credentials, Tau state, and shared Git/Jujutsu storage.

Remove verified rebuildable `target/` and `target-nix/` output across the
project root, including under retained clones or worktrees, only when no
active build or process uses it. Inspect remaining large items with:

```sh
nix run nixpkgs#dust -- -R /home/tau-fedimint/fedimint
```

Remove other verified disposable files and leave uncertain data intact.
Report removals, recovered space, remaining usage, blockers, and the paths,
sizes and reasons for retained large build directories.
