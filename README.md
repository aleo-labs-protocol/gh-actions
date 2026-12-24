# gh-actions

The reusable workflows and composite actions that aleo-labs-protocol
repositories share: running on the self-hosted runner fleet, merging
branches forward (`merge-branches.yml`), mirroring branches into
another repository (`mirror-branches.yml`), bumping crates that have
security advisories (`bump-advisories.yml`), bumping a pin to another
repository's branch (`bump-pr`), and telling Slack when a scheduled run turns
red or green (`notify-ci-state`). The fleet itself is managed
elsewhere.

This repository is public so that public repositories can call it: GitHub does
not let a public repository use actions from a private one. Nothing here is
secret.

## Using it
Several repositories run jobs on the fleet. The steps they share are published
once, as composite actions, so a fix lands once.

```yaml
jobs:
  gpu-test:
    runs-on: [self-hosted, linux, x64, gpu]
    steps:
      - uses: aleo-labs-protocol/gh-actions/.github/actions/gpu-runner-preflight@v2
      - uses: actions/checkout@v5
        with: { persist-credentials: false }
      - run: cargo test --release --features cuda      # your own command
      - uses: aleo-labs-protocol/gh-actions/.github/actions/gpu-runner-report@v2
        if: always()
```

A box starts when a job queues for its label, so a caller needs no start job.

## Fork pull requests on the fleet

GitHub holds an outside contributor's run until a maintainer approves it, and
that approval is what admits the code to the fleet. A public caller:

- sets fork-PR approval to all outside contributors
  (`all_external_contributors`). Under GitHub's default, first-time
  contributors only, a returning contributor's run starts unapproved.
  Organization members and collaborators are never asked for approval;
- keeps its fleet jobs to its own repository, so a mirror does not queue them
  for a box it cannot have.

## Merging branches

`merge-branches.yml` keeps one pull request open from each source branch into a
target branch while the source has commits the target lacks.

- A source with a glob character, such as `release/*`, stands for every
  branch it matches except the target and this workflow's `ci/merge-*`
  branches. It may match none. As in a shell `case`, `*` also matches `/`.
  Any branch pushed under the pattern gets a pull request, so protect
  branch creation there. Quote a pattern that starts with `*`, which YAML
  reads as an alias.
- The pull request comes from `ci/merge-<source>-into-<target>`. Review is
  requested from the authors and reviewers of the merged pull requests behind
  the new commits.
- A conflict is committed with its markers. The pull request gets the
  `merge-conflict` label and is a draft until people push a resolution.
- When the source moves, the next run merges it into the open pull request's
  branch. It never force-pushes that branch, so a resolution is kept.
- The target must merge these pull requests with a merge commit. A squash or
  rebase leaves the source's commits off the target, so the next run opens
  the same pull request again.

The caller owns the schedule and the concurrency group, and grants the check
job its permissions:

```yaml
on:
  schedule:
    - cron: '17 * * * *'
  workflow_dispatch:

permissions: {}

concurrency: merge-into-staging

jobs:
  merge:
    uses: aleo-labs-protocol/gh-actions/.github/workflows/merge-branches.yml@v2
    permissions: { contents: read, pull-requests: read }
    with:
      target: staging
      sources: release/*
    secrets:
      MERGE_BOT_APP_KEY: ${{ secrets.MERGE_BOT_APP_KEY }}
```

**It pushes as a GitHub App**, because a push made with `github.token` starts no
workflows. The App is the single-purpose **aleo-labs merge-bot**, because any
workflow that can read an App's key can mint every permission the App holds. It
holds contents, pull requests, issues and workflows write, and nothing else.
Install it on the calling repository.

Its key lives in an environment named **`merge-bot`** in the calling
repository, whose deployment branches admit only the target branch:

```sh
gh secret   set MERGE_BOT_APP_KEY   --env merge-bot -R <repo> < path/to/key.pem
gh variable set MERGE_BOT_CLIENT_ID --env merge-bot -R <repo> --body <client id>
```

The merge job sets that environment itself, because a calling job cannot. The
caller still passes the secret by name, as above. Its own job has no
environment, so the value it passes is empty, and the merge job receives the
environment's value instead.

The App can push changes to `.github/workflows`, so a leaked key could push a
branch whose workflow reads **repository** secrets. Keep sensitive secrets in
environments that admit only protected branches.

A bot push to a pull request keeps approvals given before it, unless the
target's rules dismiss stale approvals or require approval of the most recent
push.

### Resolving a repository's own conflicts

A caller can name a script that runs after every merge, before the commit:

```yaml
    with:
      target: staging
      sources: release/*
      post-merge: .github/merge-fixup.sh
```

- The merge runs as `git merge --no-ff --no-commit`, also when it is clean.
  The script then runs from the repository root with the merge in progress.
  It runs as a copy outside the checkout, so it cannot find files next to
  itself through `$0`.
- Its arguments are the unmerged paths, possibly none. `TARGET` and `SOURCE`
  hold the branch names.
- It may edit files and `git add` them. It must not commit or abort the merge.
  Everything it leaves in the working tree is committed, untracked files too.
- If it fails, or does not leave the same merge in progress, the job fails
  and nothing is pushed. A missing or non-executable script fails the job too.
- Paths still unmerged after it, or staged with conflict markers in them, are
  committed as they are, and the pull request is a draft, as above. If none
  are left, it is not.
- The commit message and the pull request name every path the script edited
  or resolved, so reviewers know where to look. This includes an edit to a
  cleanly merged file, such as a dependency pin the source moved.

The script is read from the target branch, never from the source or the pull
request's branch. Those take pushes without review, and the target is
protected. That protection is what makes the script trusted.

The script runs in a step with no token, and the checkout keeps no
credentials. Git asks a credential helper, which answers only in the steps
whose env has the token: the push after the script. This is not a sandbox:
the script shares the runner and the checkout with the push step. It keeps the
token out of reach of a script that misbehaves, not one written to attack. The
commit and the push run no git hooks, so a hook the script installs, say
through a cargo build, never sees the token. The checkout is a full clone, so
the script can read any branch or tag without fetching.

## Mirroring branches

`mirror-branches.yml` fast-forwards branches of a mirror repository, under the
same owner, to the caller's. The use is a private copy of a public repository,
such as `app-private` for `app`, whose `staging` follows public `staging` and
nothing else.

- Each listed branch in the mirror moves to where it is in the caller, and is
  created if the mirror lacks it.
- It never force-pushes. A mirror branch the caller's does not contain, because
  the mirror has commits of its own or the caller's branch was rewritten,
  fails the run and is left as it is. The other branches are still mirrored.
- The branch is read again just before the push, so a run that starts late, or
  queues behind another, pushes the current head rather than its trigger's. A
  push refused because another run already moved the mirror past it is not an
  error, so a caller can run on every push and on a schedule too.
- A run with nothing to mirror reads two refs and clones nothing.

```yaml
name: Mirror staging

on:
  push:
    branches: [staging]
  # Catches a push whose run failed or never started.
  schedule:
    - cron: '41 * * * *'
  workflow_dispatch:

permissions: {}

concurrency: mirror-staging

jobs:
  mirror:
    # The mirror holds this file too. Without this, the bot's push there would
    # start a run in the mirror.
    if: github.repository == 'my-org/app'
    uses: aleo-labs-protocol/gh-actions/.github/workflows/mirror-branches.yml@v2
    permissions: { contents: read }
    with:
      mirror: app-private
      branches: staging
    secrets:
      MERGE_BOT_APP_KEY: ${{ secrets.MERGE_BOT_APP_KEY }}
```

It pushes as the merge-bot App, from the caller's `merge-bot` environment, as
[Merging branches](#merging-branches) describes. Install the App on the mirror
too. The token is scoped to the mirror alone, with contents and workflows
write: the mirrored commits carry the caller's workflow files, which GitHub
refuses to take without workflows.

In the mirror, two rulesets on the mirrored branches make the bot the only
writer and fast-forwards the only change:

- `update` and `creation`, with the merge-bot App as the only bypass actor;
- `non_fast_forward` and `deletion`, with no bypass actor, so the bot cannot
  rewrite the branch either.

A bypass actor skips every rule in its ruleset, which is why they are two. With
no admin bypass, a person who must move the branch edits the first ruleset.
GitHub accepts the App as a bypass actor only once it is installed on the mirror.

The mirror also receives the caller's workflows, and runs them: its own
schedules, releases and bumps. Disable the ones that should not run there:

```sh
gh workflow disable ci.yml --repo my-org/app-private
```

A disabled workflow stays disabled when its file changes, but a new file arrives
enabled. The run warns when a fast-forward brings one, and names it in its
summary. GitHub lists a workflow only once something has triggered it, so one
that has not run yet cannot be disabled.

Dependabot runs in the mirror too, from the mirrored `dependabot.yml`, and its
entry cannot be disabled. A ruleset in the mirror that blocks creating
`dependabot/**` branches stops its pull requests.

## Bumping crates with advisories

`bump-advisories.yml` runs `cargo deny check advisories` on a branch, so pull
requests need not gate on advisories published after they were opened.

- It runs `cargo update -p` on each crate reported, then on the crates that
  depend on any still reported. It keeps an update only if fewer findings
  are left after it. The result is one pull request from
  `ci/bump-advisories-into-<target>`. A run that changes the result rebuilds
  that branch from the target and force-pushes it. A run that changes nothing
  leaves it alone, and a run with nothing to fix closes it.
- `cargo update -p foo` also unlocks foo's dependencies. A crate that accepts
  a range, such as `windows-sys = ">=0.52, <0.62"`, can then move to a lower
  version that is already in `Cargo.lock`. After each update the workflow moves
  such edges back, and `cargo metadata` rewrites the lock. It keeps an edge's
  repair only if cargo keeps the edge and adds no package. If
  `cargo metadata --locked` rejects the lock before any repair, every repair
  would look rejected, so the workflow leaves that crate as it was and warns.
- The pull request lists each version and dependency change from the target.
  It lists separately each dependency left on a lower version.
- Once the branch's tip is a commit that someone other than the App wrote or
  committed, the workflow neither force-pushes nor closes the branch. It comments
  once for each new result instead. Close the pull request to hand the branch
  back.
- What that cannot fix, it lists in one issue labelled `cargo-advisories`
  and titled for the target. It comments when an advisory is added and closes the issue when none are left.
  The fix is a raised requirement in a `Cargo.toml`, or an ignore with a
  reason in `deny.toml`.
- It tries each network operation up to three times: the cargo-deny download
  10 s apart, and the toolchain, `cargo fetch`, `cargo update`, the advisory
  database, and GitHub reads, pushes and edits 10 s and then 30 s apart. The checks run
  offline once the crates and the database are fetched, so a check that
  reports advisories runs once. A write that adds a pull request, an issue, a
  comment or a close is made once, so a lost answer cannot make it twice; its
  failure fails the run.

It pushes and writes as the merge-bot App, in the `merge-bot` environment, set
up as under [Merging branches](#merging-branches). The caller owns the schedule:

```yaml
on:
  schedule:
    - cron: '23 4 * * *'
  workflow_dispatch:

permissions: {}

concurrency: bump-advisories

jobs:
  bump:
    uses: aleo-labs-protocol/gh-actions/.github/workflows/bump-advisories.yml@v2
    permissions: { contents: read }
    with:
      target: staging
    secrets:
      MERGE_BOT_APP_KEY: ${{ secrets.MERGE_BOT_APP_KEY }}
```

The crates are updated before the App token is created, so nothing `cargo`
runs can read it.

## Bumping a pin

The `bump-pr` action opens one pull request that moves a pin, such as a
submodule or a git dependency's `rev`, to the tip of another repository's
branch. The caller finds the two commits, edits the pin and relocks. Then it
creates the App token and runs `bump-pr` as its last step.

- It commits `paths` to `pr-branch`, rebuilt from the base, and force-pushes
  it. A run whose tree matches the branch's tip leaves it alone.
- The body lists the source branch's first-parent commits. A merged pull
  request is a link, with the title from its merge commit, or from the API
  when that has no body and the token can read the repository. Under each merge it lists the pull requests that merge brought
  in. An `@` mentions no one. The body warns when the current pin has commits
  that are not on the branch.
- `upstreams` names the repositories the source merges from, one
  `owner/name rev` per line. The caller fetches each `rev` into `source-dir`,
  and a pull request merge that `rev` contains links to that repository
  instead of `source-repo`. The first line that matches wins.
- Once the branch's tip is a commit that someone other than the App wrote or
  committed, the action comments once for each new tip of the source branch
  instead. Close the pull request to hand the branch back.

Check out the base with `persist-credentials: false`. Otherwise checkout's
`github.token` overrides the App token, and the push starts no CI. The action
fails when it finds that token.

```yaml
      - uses: actions/create-github-app-token@v3
        id: app
        with:
          client-id: ${{ vars.MERGE_BOT_CLIENT_ID }}
          private-key: ${{ secrets.MERGE_BOT_APP_KEY }}
          permission-contents: write
          permission-pull-requests: write
          permission-workflows: write
      - uses: aleo-labs-protocol/gh-actions/.github/actions/bump-pr@v2
        with:
          token: ${{ steps.app.outputs.token }}
          app-slug: ${{ steps.app.outputs.app-slug }}
          source-repo: owner/dependency
          source-dir: ${{ runner.temp }}/dependency  # a clone with both commits
          source-branch: staging
          current: ${{ steps.revs.outputs.current }}
          latest: ${{ steps.revs.outputs.latest }}
          base-branch: staging
          pr-branch: ci/bump-dependency
          title: Bump dependency to staging
          paths: |
            Cargo.toml
            Cargo.lock
          upstreams: owner/upstream refs/upstream/staging  # optional
```

## Telling Slack when CI turns red

The `notify-ci-state` action posts to Slack when a scheduled run's state
changes: once when the branch turns red, with the jobs that failed, and once
when it is green again. A pass, or a failure that was already red, posts
nothing.

- Each message names the repository, the workflow's `name:` and the branch,
  such as ``o/r `CI` on staging is red``. Each workflow file has its own state,
  so one workflow's green says nothing about another's red.
- A run that is not `checked`, or whose `result` is not `success` or
  `failure`, records and posts nothing. A run the guard skipped or someone
  cancelled says nothing about the branch.
- The state is an artifact named
  `ci-state-<workflow file>-<branch>-<success|failure>`, kept 90 days. It
  counts only when the run that uploaded it is this repository's, not a
  fork's, of the same branch, workflow file and event. Any run can upload an
  artifact of any name.
- The previous state is the one from the newest run, not the newest upload.
  A run older than that, such as a re-run of an old run, records and posts
  nothing. With no previous state, a red run posts and a green one does not.
- The state is recorded before the post. When Slack refuses the post, the
  action warns and the next run does not repeat it. When the upload fails, the
  job fails and the next run posts the change.
- `github.token` reads the artifacts and the run's jobs, so the job needs
  `actions: read`. The Slack token is a bot token with `chat:write`, and the
  bot must be in the channel.
- Keep the Slack token in a repository environment, such as `ci-notify`,
  whose deployment branch policy admits only the scheduled branch, and set
  `environment:` on the job. A repository or organization secret reaches a
  workflow on any branch, so anyone who can push a branch could read it.

```yaml
  notify:
    if: always() && github.event_name == 'schedule'
    needs: [guard, test, lint]  # every job in the run
    runs-on: ubuntu-latest
    environment: ci-notify  # holds CI_SLACK_TOKEN; admits only staging
    permissions: { actions: read }
    steps:
      - uses: aleo-labs-protocol/gh-actions/.github/actions/notify-ci-state@v2
        with:
          slack-token: ${{ secrets.CI_SLACK_TOKEN }}
          channel: ${{ vars.CI_SLACK_CHANNEL || '#ci' }}
          result: ${{ contains(needs.*.result, 'failure') && 'failure' || contains(needs.*.result, 'cancelled') && 'cancelled' || 'success' }}
          checked: ${{ needs.guard.outputs.checked }}  # 'true' when this run ran the tests
```

## Versioning

Callers pin a major tag, currently `@v2`. Every caller should run
`check-shared-refs`: it fails on a ref that is not `@vN`. A branch can be deleted
or pushed to, and a SHA never sees the fixes that move the tag.

A ruleset on all tags restricts creating, **updating** and deleting them to its
bypass list. Moving a major tag is an update, and it changes what every caller
runs at once, so move it deliberately. A change callers must adapt to gets a new
major tag instead.

**To try a change before it is released**, point a caller branch at a branch
here. `check-shared-refs` fails on it, so it cannot be merged by accident.

The actions the shared workflows use run with their callers' credentials, such
as an App key. A caller pins this repository, not what it pulls
in, so they are pinned to commit SHAs; Dependabot proposes the updates.

## Development

```sh
./lint-workflow-shell.sh   # shellcheck the shell inside the workflow and action YAML
./test.sh                  # the steps' own shell, run against stubs
```
