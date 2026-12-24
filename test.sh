#!/usr/bin/env bash
# test.sh — checks the shared workflows and actions.
#
# Wherever a step's behaviour is under test, its OWN shell is extracted from the
# YAML and run against stubs, so a test cannot pass by re-implementing the rule.
#
#   ./test.sh
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0

ck() { if [[ "$2" == "$3" ]]; then printf '  ok   %-28s %s\n' "$1" "$2"; pass=$((pass+1));
       else printf '  FAIL %-28s got %q want %q\n' "$1" "$2" "$3"; fail=$((fail+1)); fi }

echo "== check-shared-refs: pinned, and pointing here =="
# The pin check passed vacuously once already: it keyed on an org, the repos
# moved, and no matches reads as "everything is pinned". Run the real thing --
# the whole step, not the pattern alone, because the all-clear is a claim about
# having matched something.
# To the end of the block, not the end of the FILE: `,$p` swept up any step
# added after it and eval'd the YAML as bash.
csr_run=$(sed -n '/^      run: |$/,/^[^ ]/p' "$REPO/.github/actions/check-shared-refs/action.yml" \
          | tail -n +2 | sed -n 's/^        //p')
# `cd || exit 99`, not `cd &&`: a typo'd fixture path otherwise returns 1 and
# makes "matching nothing fails instead of passing" pass for the wrong reason.
csr_out() { ( cd "$1" || exit 99; eval "$csr_run" ) 2>&1; }
csr_rc()  { ( cd "$1" || exit 99; eval "$csr_run" >/dev/null 2>&1 ); echo "$?"; }
csr_fixture() { mkdir -p "$csr_tmp/$1/.github/workflows"; cat > "$csr_tmp/$1/.github/workflows/f.yml"; }

csr_tmp="$(mktemp -d)"
csr_fixture mixed <<'WF'
      - uses: aleo-labs-protocol/gh-actions/.github/actions/x@some-branch
      - uses: "aleo-labs-protocol/gh-actions/.github/actions/y@trial"
      - uses: aleo-labs-protocol/gh-actions/.github/actions/z@v1
WF
ck "the pin check catches an unpinned ref, quoted or not" \
   "$(csr_out "$csr_tmp/mixed" | grep -c 'gh-actions/.github/actions/[xy]@')" "2"
ck "and does not flag a pinned one" \
   "$(csr_out "$csr_tmp/mixed" | grep -c '@v1')" "0"
# A SHA pin never sees the fixes that move the tag.
csr_fixture sha <<'WF'
      - uses: aleo-labs-protocol/gh-actions/.github/workflows/merge-branches.yml@0123456789abcdef0123456789abcdef01234567
WF
ck "a SHA pin fails" "$(csr_rc "$csr_tmp/sha")" "1"
# Another org's repo of the same name is not this one, and its refs are theirs.
csr_fixture foreign <<'WF'
      - uses: aleo-labs-protocol/gh-actions/.github/actions/z@v1
      - uses: someone-else/gh-actions/.github/actions/x@main
WF
ck "another org's gh-actions is not held to the pin" "$(csr_rc "$csr_tmp/foreign")" "0"
csr_fixture none <<'WF'
      - uses: actions/checkout@v4
WF
ck "matching nothing fails instead of passing" "$(csr_rc "$csr_tmp/none")" "1"
# What the callers are told to write is the README's own `uses:` examples, so
# the check is run over those rather than over a path retyped here: the day the
# documentation and the pattern stop naming the same repo, this goes red.
grep -ohE 'uses:[[:space:]]*["'"'"']?[A-Za-z0-9._-]+/gh-actions/[^[:space:]]+' "$REPO/README.md" \
  | sed 's/^/      - /' | csr_fixture readme
ck "the refs the README documents are seen, and pinned" "$(csr_rc "$csr_tmp/readme")" "0"
rm -rf "$csr_tmp"
# And they all name ONE repository. Each of those lines is copied into a caller
# repo, and GitHub does not redirect a moved path.
ck "the README documents one repository, not two" \
   "$(grep -ohE 'uses:[[:space:]]*["'"'"']?[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/[.]github/' "$REPO/README.md" \
      | sed -E 's/^uses:[[:space:]]*["'"'"']?//' | awk -F/ '{print $2}' \
      | LC_ALL=C sort -u | tr '\n' ' ')" "gh-actions "


echo "== what callers run is pinned =="
# A shared workflow or action runs with its caller's credentials, such as
# an App key. A caller pins this repository at a tag, not what it
# pulls in, so an action used by tag is trusted to whoever can move that tag. A
# SHA cannot be moved; dependabot.yml keeps the pins current. ci.yml is this
# repository's own CI, which no caller runs.
ck "every action the workflows and actions use is pinned to a SHA" \
   "$(find "$REPO/.github/workflows" "$REPO/.github/actions" \( -name '*.yml' -o -name '*.yaml' \) ! -path '*/workflows/ci.yml' -print0 \
      | xargs -0 grep -hoE '^[[:space:]]*-?[[:space:]]*uses:[[:space:]]*[^[:space:]#]+' \
      | sed -E 's/.*uses:[[:space:]]*//' | grep -vE '@[0-9a-f]{40}$' | tr '\n' ' ')" ""

echo "== shared actions are wired for other repos =="
# These are consumed by other repositories. A rename or a dropped input breaks
# their CI, not this repo's, so it is worth pinning here.
for a in gpu-runner-preflight gpu-runner-report runner-job-setup check-shared-refs bump-pr notify-ci-state; do
  ck "$a action exists" "$([[ -f "$REPO/.github/actions/$a/action.yml" ]] && echo yes || echo no)" "yes"
  ck "$a is composite"  "$(grep -c 'using: composite' "$REPO/.github/actions/$a/action.yml")" "1"
done
# The two preflights protect different things, deliberately: job-setup protects
# the target dir it just named, which where the box sets CI_TARGET_ROOT is shared
# by every job of the repository and lives outside the work root; gpu-test keeps
# its target beside the checkout, so gpu-runner-preflight protects the work root
# and covers it. What must stay aligned is the guard path and the missing-guard
# error, so those are pinned rather than the whole step.
ck "job setup falls back to a dir per job without it" \
   "$(grep -cF 'target="${RUNNER_WORKSPACE}/${TARGET_NAME}-target"' "$REPO/.github/actions/runner-job-setup/action.yml")" "1"
ck "and shares one dir per repo with it" \
   "$(grep -cF 'target="${CI_TARGET_ROOT}/${GITHUB_REPOSITORY/\//-}"' "$REPO/.github/actions/runner-job-setup/action.yml")" "1"
# The guard finds build dirs by CACHEDIR.TAG, and cargo writes it only when it
# creates the dir itself -- which mkdir -p prevents. Untagged means invisible to
# the cap, to sweep and to escalate.
ck "job setup tags the target dir for the guard" \
   "$(grep -c "CACHEDIR.TAG" "$REPO/.github/actions/runner-job-setup/action.yml")" "2"
ck "job setup protects the dir it is about to fill" \
   "$(grep -cF 'preflight "${CARGO_TARGET_DIR}"' "$REPO/.github/actions/runner-job-setup/action.yml")" "1"
ck "the GPU preflight protects its work root" \
   "$(grep -cF 'preflight "${RUNNER_WORKSPACE}"' "$REPO/.github/actions/gpu-runner-preflight/action.yml")" "1"
ck "both take the same guard path" \
   "$(python3 -c "
import yaml
def g(n): return yaml.safe_load(open('$REPO/.github/actions/'+n+'/action.yml'))['inputs']['disk-guard']
print('same' if g('gpu-runner-preflight') == g('runner-job-setup') else 'DIFFER')
")" "same"
ck "both refuse a box with no guard" \
   "$(grep -lF 'is missing or not executable' "$REPO/.github/actions/gpu-runner-preflight/action.yml" \
      "$REPO/.github/actions/runner-job-setup/action.yml" | wc -l | tr -d ' ')" "2"
# Inert on a hosted runner: every step is gated on the box.
ck "job setup gates every step on the box" \
   "$(f="$REPO/.github/actions/runner-job-setup/action.yml"; [[ $(grep -c "if: runner.environment == 'self-hosted'" "$f") == $(grep -c '^    - name:' "$f") ]] && echo yes || echo no)" "yes"

# The sccache four, re-asserted through GITHUB_ENV. Run rather than
# grepped, because what matters is which names come out and where they come
# FROM: the box's file, not the step's own environment, which a job-level `env:`
# has already reached. Only the source path is rewritten -- so a step that read
# anything else would fall through to this machine's real /etc/environment and
# fail the first check below.
sc_env_tmp="$(mktemp -d)"
python3 -c "
import yaml
d = yaml.safe_load(open('$REPO/.github/actions/runner-job-setup/action.yml'))
st = [s for s in d['runs']['steps'] if s.get('name') == 'sccache environment'][0]
open('$sc_env_tmp/sccache.sh','w').write(st['run'].replace('/etc/environment','$sc_env_tmp/environment'))
"
sccache_env() { # /etc/environment contents -> the lines that reach GITHUB_ENV
  printf '%s\n' "$1" > "$sc_env_tmp/environment"; : > "$sc_env_tmp/github_env"
  # The process environment a job-level `env:` block would have left behind.
  RUSTC_WRAPPER="" CARGO_INCREMENTAL=1 SCCACHE_DIR=/tmp/elsewhere SCCACHE_CACHE_SIZE=1G \
    GITHUB_ENV="$sc_env_tmp/github_env" bash "$sc_env_tmp/sccache.sh" >/dev/null
  tr '\n' '|' < "$sc_env_tmp/github_env"
}
ck "re-asserted from the box, not the override" \
   "$(sccache_env 'PATH="/usr/local/sbin:/usr/bin"
CUDA_HOME="/usr/local/cuda"
RUSTC_WRAPPER=/usr/local/bin/sccache
CARGO_INCREMENTAL=0
SCCACHE_DIR=/var/cache/sccache
SCCACHE_CACHE_SIZE=60G')" \
   "RUSTC_WRAPPER=/usr/local/bin/sccache|CARGO_INCREMENTAL=0|SCCACHE_DIR=/var/cache/sccache|SCCACHE_CACHE_SIZE=60G|"
# `SCCACHE_DIR=` empty turns sccache off, and bootstrap.sh then leaves none of
# the four in /etc/environment. Inventing a value here would point RUSTC_WRAPPER
# at a binary the box never installed and break every build on it.
ck "a box with sccache off re-asserts nothing" \
   "$(sccache_env 'PATH="/usr/bin"
CUDA_HOME="/usr/local/cuda"')" \
   ""
# /etc/environment is conventionally quoted, and GITHUB_ENV is not: a wrapper
# arriving as "/usr/local/bin/sccache" names a path that does not exist.
ck "quotes are stripped on the way through" \
   "$(sccache_env 'RUSTC_WRAPPER="/usr/local/bin/sccache"')" \
   "RUSTC_WRAPPER=/usr/local/bin/sccache|"
# A box provisioned outside bootstrap.sh has no such file. Every job on it
# should build slowly, not fail at setup -- refusing an unprovisioned box is the
# disk preflight's job, and it says why.
rm -f "$sc_env_tmp/environment"; : > "$sc_env_tmp/github_env"
ck "no environment file is not a job failure" \
   "$(GITHUB_ENV="$sc_env_tmp/github_env" bash "$sc_env_tmp/sccache.sh" >/dev/null 2>&1 \
      && echo "rc=0 $(cat "$sc_env_tmp/github_env")")" "rc=0 "
rm -rf "$sc_env_tmp"
# Values reach these scripts through `env:`, never interpolated into the body.
# That is what keeps them lintable -- a `${{ }}` inside a run block is not valid
# shell, so lint-workflow-shell.sh has to skip any block containing one.
#
# Asserted on POSITIVE evidence, not on the absence of a skip line. `grep -c` on
# empty input prints 0, so comparing a skip count to "0" also passes when the
# linter exited early and printed nothing at all -- which it does when shellcheck
# is missing or PyYAML is unavailable. Both were reachable.
lint_out="$(PATH="${SHELLCHECK_DIR:-/usr/bin}:$PATH" "$REPO/lint-workflow-shell.sh" 2>&1)"
lint_rc=$?
ck "linter succeeds"        "$lint_rc" "0"
ck "run blocks extracted"   "$(grep -c 'extracted [1-9]' <<<"$lint_out")" "1"
ck "no \${{ }} in run bodies" "$(grep -c 'skip (contains' <<<"$lint_out")" "0"

echo "== gpu-runner-preflight: which GPU it decides it landed on =="
# Extracted from the action YAML, not copied: this
# step is consumed by two other repositories, and its whole job is to classify a
# string nobody here can see until a job lands on unfamiliar hardware.
#
# When the driver is not loaded, nvidia-smi exits 9 and prints its explanation
# to STDOUT, so the step has to echo what it captured or the job says only
# "Process completed with exit code 9". Mocking nvidia-smi is the only way to
# run these branches without the hardware.
PF="$REPO/.github/actions/gpu-runner-preflight/action.yml"
pf_tmp="$(mktemp -d)"; mkdir -p "$pf_tmp/bin"
python3 -c "
import yaml
d = yaml.safe_load(open('$PF'))
st = [s for s in d['runs']['steps'] if s.get('name') == 'Which GPU actually ran'][0]
open('$pf_tmp/gpu.sh', 'w').write(st['run'])
"
cat > "$pf_tmp/bin/nvidia-smi" <<'SMIEOF'
#!/usr/bin/env bash
# Mock nvidia-smi. SMI_OUT is what it prints, SMI_RC what it exits with.
# Printing to STDOUT even when failing is not an oversight -- it is exactly what
# the real one does, and the reason the old code swallowed the message.
printf '%s\n' "$SMI_OUT"
exit "${SMI_RC:-0}"
SMIEOF
chmod +x "$pf_tmp/bin/nvidia-smi"

which_gpu() { # smi_output  smi_rc -> annotations, joined; plus the exit code
  SMI_OUT="$1" SMI_RC="${2:-0}" EXPECTED_GPU=L4 \
  GITHUB_STEP_SUMMARY="$pf_tmp/summary" PATH="$pf_tmp/bin:$PATH" \
  bash "$pf_tmp/gpu.sh" 2>&1 | grep -E "^::(warning|error)::" | tr '\n' '|'
}

# A whole L4: the deployment card itself, so nothing to say.
ck "full L4 passes quietly" \
   "$(which_gpu 'NVIDIA L4, 8.9, 23034 MiB')" \
   ""
# The trailing comma is what keeps this from matching "L4," inside "L40S," --
# an L40S has roughly twice the memory, so a test that would exhaust the
# deployment card passes on one and proves less than it appears to.
ck "L40S still warns (the comma matters)" \
   "$(which_gpu 'NVIDIA L40S, 8.9, 46068 MiB')" \
   "::warning::ran on NVIDIA L40S, 8.9, 46068 MiB, not the L4 this code deploys to — a failure that depends on the deployment card's limits may not reproduce here|"
ck "an A10G warns too" \
   "$(which_gpu 'NVIDIA A10G, 8.6, 23028 MiB')" \
   "::warning::ran on NVIDIA A10G, 8.6, 23028 MiB, not the L4 this code deploys to — a failure that depends on the deployment card's limits may not reproduce here|"
# The regression this section exists for: a driver that did not load must say so.
ck "driver failure names itself, not just exit 9" \
   "$(which_gpu "NVIDIA-SMI has failed because it couldn't communicate with the NVIDIA driver." 9)" \
   "::error::nvidia-smi failed with exit 9; this box has no usable GPU.|::error::Exit 9 is NVML's \"driver not loaded\", usually a kernel update the DKMS modules were not rebuilt for.|"
# And it must still FAIL. Reporting the reason is worthless if the job goes
# green on a box with no GPU.
SMI_OUT="NVIDIA-SMI has failed" SMI_RC=9 EXPECTED_GPU=L4 \
  GITHUB_STEP_SUMMARY="$pf_tmp/summary" PATH="$pf_tmp/bin:$PATH" \
  bash "$pf_tmp/gpu.sh" >/dev/null 2>&1
ck "driver failure still fails the step" "$?" "9"

echo "== merge-branches: which sources need a run =="
mb_tmp="$(mktemp -d)"; mkdir -p "$mb_tmp/bin-check" "$mb_tmp/bin"
python3 -c "
import yaml
d = yaml.safe_load(open('$REPO/.github/workflows/merge-branches.yml'))
st = {x.get('name'): x for j in d['jobs'].values() for x in j['steps'] if x.get('name')}
open('$mb_tmp/check.sh', 'w').write(st['Find the sources with commits to merge']['run'])
"
# Both stubs answer `pr list` with JSON run through the step's own --jq, so the
# step's filtering is what is tested.
cat > "$mb_tmp/jq_arg" <<'JQEOF'
jq_arg() { local prev=; for a in "$@"; do [ "$prev" = --jq ] && { echo "$a"; return; }; prev=$a; done; }
JQEOF
# AHEAD_<src> is how far the source is ahead of the target ("fail" fails the
# call), OPEN_<src> and FORK_<src> how many pull requests from this repository
# and from forks are open from its branch, MISSING_<src> how many of the
# source's commits that branch lacks. <src> has each character that cannot be in
# a variable name replaced by `_`. BRANCHES lists the repository's branches
# ("fail" fails the listing).
cat > "$mb_tmp/bin-check/gh" <<'GHEOF'
#!/bin/bash
. "$MB_JQ_ARG"
var() { local s=$2; echo "$1_${s//[^A-Za-z0-9_]/_}"; }
case "$*" in
  *matching-refs/heads/*) [ "$BRANCHES" = fail ] && { echo '{"message":"Server Error"}'; exit 1; }
    jq -n --arg p "${3#*matching-refs/heads/}" --arg b "$BRANCHES" \
      '[$b | split(" ")[] | select(startswith($p)) | {ref: "refs/heads/\(.)"}]' | jq -r "$(jq_arg "$@")";;
  *"compare/$TARGET..."*) v=$(var AHEAD "${2##*...}")
    [ "${!v}" = fail ] && { echo '{"message":"Not Found"}'; exit 1; }
    echo "${!v}";;
  *"pr list"*) h="$*"; h="${h#*--head ci/merge-}"; o=$(var OPEN "${h%%-into-*}"); f=$(var FORK "${h%%-into-*}")
    jq -n --argjson o "${!o:-0}" --argjson f "${!f:-0}" \
      '[range($f) | {isCrossRepository: true}] + [range($o) | {isCrossRepository: false}]' \
      | jq -r "$(jq_arg "$@")";;
  *compare/ci/merge-*) s="${2#*compare/ci/merge-}"; v=$(var MISSING "${s%%-into-*}"); echo "${!v}";;
  *) echo "unexpected: gh $*" >&2; exit 1;;
esac
GHEOF
chmod +x "$mb_tmp/bin-check/gh"
mb_check() { # env assignments -> the pending sources, then " rc=N" if the step failed
  : > "$mb_tmp/out"
  env "$@" PATH="$mb_tmp/bin-check:$PATH" MB_JQ_ARG="$mb_tmp/jq_arg" REPO=o/r TARGET=staging \
    GITHUB_OUTPUT="$mb_tmp/out" bash "$mb_tmp/check.sh" >/dev/null 2>&1
  local rc=$?
  printf '%s' "$(sed -n 's/^pending=//p' "$mb_tmp/out" | jq -c '[.[].source]')"
  [ "$rc" = 0 ] || printf ' rc=%s' "$rc"
}
ck "nothing ahead, nothing to run" \
   "$(mb_check SOURCES='testnet mainnet' AHEAD_testnet=0 AHEAD_mainnet=0)" '[]'
ck "ahead with no pull request" \
   "$(mb_check SOURCES='testnet mainnet' AHEAD_testnet=3 AHEAD_mainnet=0)" '["testnet"]'
ck "an open pull request carries it" \
   "$(mb_check SOURCES='testnet' AHEAD_testnet=3 OPEN_testnet=1 MISSING_testnet=0)" '[]'
ck "the source moved past it" \
   "$(mb_check SOURCES='testnet' AHEAD_testnet=4 OPEN_testnet=1 MISSING_testnet=1)" '["testnet"]'
ck "both sources, in order" \
   "$(mb_check SOURCES='testnet mainnet' AHEAD_testnet=1 AHEAD_mainnet=2)" '["testnet","mainnet"]'
ck "each names the branch it merges into" \
   "$(mb_check SOURCES='testnet' AHEAD_testnet=1 >/dev/null; sed -n 's/^pending=//p' "$mb_tmp/out")" \
   '[{"source":"testnet","branch":"ci/merge-testnet-into-staging"}]'
ck "a fork's pull request is not ours" \
   "$(mb_check SOURCES='testnet' AHEAD_testnet=3 FORK_testnet=1 MISSING_testnet=0)" '["testnet"]'
ck "one source failing skips only it" \
   "$(mb_check SOURCES='testnet mainnet' AHEAD_testnet=fail AHEAD_mainnet=2)" '["mainnet"] rc=1'
ck "a source that is the target fails" \
   "$(mb_check SOURCES='staging' AHEAD_staging=0)" ' rc=1'
ck "a pattern stands for the branches it matches" \
   "$(mb_check SOURCES='release/*' BRANCHES='release/v4.12 release/v4.13 releases staging' \
      AHEAD_release_v4_12=0 AHEAD_release_v4_13=2)" '["release/v4.13"]'
ck "a pattern's branch names its pull request's" \
   "$(mb_check SOURCES='release/*' BRANCHES='release/v4.13' AHEAD_release_v4_13=1 >/dev/null; sed -n 's/^pending=//p' "$mb_tmp/out")" \
   '[{"source":"release/v4.13","branch":"ci/merge-release/v4.13-into-staging"}]'
ck "a pattern matching nothing passes" \
   "$(mb_check SOURCES='release/*' BRANCHES='staging')" '[]'
ck "a pattern skips the target" \
   "$(mb_check SOURCES='stag*' BRANCHES='staging')" '[]'
ck "patterns and names together" \
   "$(mb_check SOURCES='mainnet release/*' BRANCHES='mainnet release/v4.13' AHEAD_mainnet=1 AHEAD_release_v4_13=1)" \
   '["mainnet","release/v4.13"]'
ck "a branch matched twice runs once" \
   "$(mb_check SOURCES='release/v4.13 release/* release/v4*' BRANCHES='release/v4.13' AHEAD_release_v4_13=1)" \
   '["release/v4.13"]'
ck "sources on separate lines" \
   "$(mb_check SOURCES=$'mainnet\nrelease/*' BRANCHES='release/v4.13' AHEAD_mainnet=1 AHEAD_release_v4_13=1)" \
   '["mainnet","release/v4.13"]'
ck "a pattern skips this workflow's branches" \
   "$(mb_check SOURCES='*/v4.13*' BRANCHES='release/v4.13 ci/merge-release/v4.13-into-staging' AHEAD_release_v4_13=1)" \
   '["release/v4.13"]'
ck "a failed listing skips only it" \
   "$(mb_check SOURCES='mainnet release/*' BRANCHES=fail AHEAD_mainnet=1)" '["mainnet"] rc=1'
mkdir -p "$mb_tmp/cwd/release-x"
ck "a pattern is not a path" \
   "$(cd "$mb_tmp/cwd" && mb_check SOURCES='release*' BRANCHES='release/v4.13' AHEAD_release_v4_13=1)" '["release/v4.13"]'

echo "== merge-branches: merging, conflicts and reviewers =="
# A real git remote, so the merge, the push and what the branch ends up holding
# are git's own answers. Commit subjects stand in for the API: `pr:N:login` is
# a commit from merged pull request N by login, `direct:login` one with none.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$mb_tmp/gitconfig"
git config -f "$GIT_CONFIG_GLOBAL" user.name test
git config -f "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config -f "$GIT_CONFIG_GLOBAL" init.defaultBranch staging
git config -f "$GIT_CONFIG_GLOBAL" advice.detachedHead false
git init -q --bare "$mb_tmp/origin.git"
# Logs pushes into the same log as the gh stub, so their order is checked.
printf '#!/bin/sh\necho push >> %q\n' "$mb_tmp/log" > "$mb_tmp/origin.git/hooks/pre-receive"
chmod +x "$mb_tmp/origin.git/hooks/pre-receive"
cat > "$mb_tmp/bin/gh" <<'GHEOF'
#!/bin/bash
[ "${GH_TOKEN:-}" = tok-SECRET ] || { echo "gh without the app token: gh $*" >&2; exit 1; }
. "$MB_JQ_ARG"
args="$*"
lookup_fail() { [ -n "${MB_LOOKUP_FAIL:-}" ] && { echo '{"message":"Bad credentials"}'; exit 1; }; }
case "$*" in
  "pr list"*) [ -n "${MB_ON_PR_LIST:-}" ] && bash "$MB_ON_PR_LIST" >/dev/null 2>&1
    jq -n --arg o "$MB_PR" --arg f "${MB_FORK_PR:-}" \
      '[($f | select(. != "") | {number: tonumber, isCrossRepository: true}),
        ($o | select(. != "") | {number: tonumber, isCrossRepository: false})]' \
      | jq -r "$(jq_arg "$@")";;
  "api users/"*) echo 12345;;
  *"/commits/"*"/pulls "*) lookup_fail; s=${args#*/commits/}; s=$(git log -1 --format=%s "${s%%/*}")
    [[ $s == pr:* ]] && { s=${s#pr:}; echo "${s%%:*} ${s#*:}"; };;
  *"/commits/"*) lookup_fail; s=${args#*/commits/}; s=$(git log -1 --format=%s "${s%% *}")
    [[ $s == direct:* ]] && echo "${s#direct:}";;
  *"/pulls/7/reviews"*) lookup_fail; printf 'bob\nalice\nrenovate[bot]\n';;
  *"/pulls/14/reviews"*) lookup_fail; seq -f 'r%02g' 20;;
  *"/reviews"*) lookup_fail; echo frank;;
  *requested_reviewers*|"label create"*|"pr comment"*|"pr edit"*|"pr ready"*) echo "gh $*" >> "$MB_LOG";;
  "pr create"*) echo "gh $*" >> "$MB_LOG"; echo https://github.com/o/r/pull/42;;
  *) echo "unexpected: gh $*" >&2; exit 1;;
esac
GHEOF
chmod +x "$mb_tmp/bin/gh"

git init -q "$mb_tmp/seed"
mb_git() { git -C "$mb_tmp/seed" "$@"; }
mb_commit() { # branch subject file content ("-" deletes the file)
  mb_git checkout -q "$1"
  if [ "$4" = - ]; then mb_git rm -q "$3"; else echo "$4" > "$mb_tmp/seed/$3"; mb_git add "$3"; fi
  mb_git commit -q -m "$2"
  mb_git push -q origin "$1"
}
mb_git remote add origin "$mb_tmp/origin.git"
echo 1 > "$mb_tmp/seed/a"; echo 1 > "$mb_tmp/seed/c"
mb_git add a c; mb_git commit -q -m base
mb_git branch testnet; mb_git branch mainnet
mb_git push -q origin staging testnet mainnet
mb_commit staging "staging edits c" c 2
mb_commit testnet "pr:7:alice" a 2
mb_commit testnet "direct:carol" b 1
mb_commit mainnet "pr:9:dave" c -

# The merge job's steps, each run as the runner would: only if its `if:` holds,
# and with the env its YAML gives it. The app token is tok-SECRET, so a step
# or script that can see it is caught.
cat > "$mb_tmp/step.py" <<'PYEOF'
import re, sys, yaml
wf, name, outputs, script, *inputs = sys.argv[1:]
d = yaml.safe_load(open(wf))
st = next(x for x in d['jobs']['merge']['steps'] if x.get('name') == name)
inputs = dict(i.split('=', 1) for i in inputs)
outs = dict(l.rstrip('\n').split('=', 1) for l in open(outputs) if '=' in l)
def ref(r):
    r = r.strip()
    if r == 'steps.app.outputs.token': return 'tok-SECRET'
    if r == 'steps.app.outputs.app-slug': return 'merge-bot'
    if r.startswith('steps.merge.outputs.'): return outs.get(r[len('steps.merge.outputs.'):], '')
    if r.startswith('inputs.'): return inputs.get(r[len('inputs.'):], '')
    sys.exit('unknown expression: ' + r)
def holds(c):
    for part in c.split('&&'):
        m = re.fullmatch(r"\s*(\S+)\s*(==|!=)\s*'([^']*)'\s*", part)
        if not m: sys.exit('unknown condition: ' + part)
        if (ref(m[1]) == m[3]) != (m[2] == '=='): return False
    return True
print('run' if 'if' not in st or holds(st['if']) else 'skip')
for k, v in (st.get('env') or {}).items():
    print(k + '=' + re.sub(r'\$\{\{(.*?)\}\}', lambda m: ref(m[1]), str(v)))
open(script, 'w').write(st['run'])
PYEOF
mb_wf="$REPO/.github/workflows/merge-branches.yml"
mb_step() { # step name -> its exit code; skipped when its condition is false
  local e rc
  mapfile -t e < <(python3 "$mb_tmp/step.py" "$mb_wf" "$1" "$mb_tmp/outputs" "$mb_tmp/step.sh" ${MB_POST_MERGE:+"post-merge=$MB_POST_MERGE"})
  case "${e[0]:-}" in run) ;; skip) return 0;; *) echo "step.py failed for $1"; return 98;; esac
  ( cd "$mb_tmp/work" || exit 99
    env "${e[@]:1}" PATH="$mb_tmp/bin:$PATH" MB_LOG="$mb_tmp/log" MB_PR="$MB_PR" MB_JQ_ARG="$mb_tmp/jq_arg" REPO=o/r \
      TARGET=staging SOURCE="$MB_SOURCE" BRANCH="ci/merge-$MB_SOURCE-into-staging" \
      GITHUB_SERVER_URL=https://github.com GITHUB_RUN_ID=1 GITHUB_WORKFLOW=w \
      RUNNER_TEMP="$mb_tmp/runner" GITHUB_OUTPUT="$mb_tmp/outputs" bash "$mb_tmp/step.sh" )
}
mb_run() { # source  open-pr-number-or-empty -> the job's exit code
  rm -rf "$mb_tmp/work" "$mb_tmp/runner"
  git clone -q --branch staging "$mb_tmp/origin.git" "$mb_tmp/work"
  mkdir "$mb_tmp/runner"
  : > "$mb_tmp/log"; : > "$mb_tmp/outputs"
  local MB_SOURCE=$1 MB_PR=$2
  { mb_step "Merge the source without committing" &&
    mb_step "Run the post-merge script" &&
    mb_step "Commit, push, and open or update the pull request"; } > "$mb_tmp/out" 2>&1
  echo "$?"
}
mb_order() { grep -oE '^(push|gh (label create|pr create|pr edit|pr ready|pr comment))' "$mb_tmp/log" | tr '\n' '|'; }
mb_reviewers() { sed -n 's/.*reviewers\[\]=\([^ ]*\).*/\1/p' "$mb_tmp/log" | tr '\n' ' '; }
mb_tip() { git -C "$mb_tmp/origin.git" rev-parse "refs/heads/ci/merge-$1-into-staging"; }
mb_has() { git -C "$mb_tmp/origin.git" merge-base --is-ancestor "$2" "$(mb_tip "$1")"; echo "$?"; }
# A person pushing to the bot's branch: checks it out, changes a file, pushes.
mb_human() { # source file content -> the pushed commit
  local b="ci/merge-$1-into-staging"
  mb_git fetch -q origin
  mb_git checkout -q -B "$b" "origin/$b"
  mb_commit "$b" "resolve $2" "$2" "$3"
  mb_git rev-parse HEAD
}

ck "clean: the step succeeds"          "$(mb_run testnet '')" "0"
ck "clean: pushes, then opens"         "$(mb_order)" "push|gh pr create|"
ck "clean: not a draft"                "$(grep -c -- '--draft' "$mb_tmp/log")" "0"
ck "clean: the branch holds testnet"   "$(mb_has testnet "$(mb_git rev-parse testnet)")" "0"
# alice wrote #7 and reviewed it too, renovate[bot] is not a person, and carol's
# commit has no pull request.
ck "clean: authors and reviewers"      "$(mb_reviewers)" "alice bob carol "

ck "rerun: the step succeeds"          "$(mb_run testnet 42)" "0"
ck "rerun: does nothing"               "$(cat "$mb_tmp/log")" ""

# mainnet deletes c, which staging edited: a conflict that leaves no markers.
ck "conflict: the step succeeds"       "$(mb_run mainnet '')" "0"
ck "conflict: labels before the push"  "$(mb_order)" "gh label create|push|gh pr create|"
ck "conflict: opened as a draft"       "$(grep -c -- '--draft --label merge-conflict' "$mb_tmp/log")" "1"
ck "conflict: the commit names c" \
   "$(git -C "$mb_tmp/origin.git" log -1 --format=%B "$(mb_tip mainnet)" | grep -c '^    c$')" "1"
ck "conflict: author and reviewer"     "$(mb_reviewers)" "dave frank "

resolved=$(mb_human mainnet c -)
mb_commit mainnet "pr:11:erin" d 1
# hana merged a branch carrying pull request #99 and pushed the merge directly,
# so the merge commit has no pull request but #99's people are still asked.
mb_git checkout -q -b side mainnet
mb_commit side "pr:99:ivan" e 1
mb_git checkout -q mainnet
mb_git merge -q --no-ff -m "direct:hana" side
mb_git push -q origin mainnet
# A fork's pull request from a branch of the same name is listed first.
ck "update: the step succeeds"         "$(MB_FORK_PR=77 mb_run mainnet 43)" "0"
ck "update: pushes, then comments"     "$(mb_order)" "push|gh pr comment|"
ck "update: on ours, not the fork's"   "$(grep -c '^gh pr comment 43 ' "$mb_tmp/log")" "1"
# frank reviewed #11 and #99, so he comes first.
ck "update: inside a direct merge"     "$(mb_reviewers)" "frank erin hana ivan "
ck "update: keeps the resolution"      "$(mb_has mainnet "$resolved")" "0"
ck "update: carries the new commit"    "$(mb_has mainnet "$(mb_git rev-parse mainnet)")" "0"

# Someone edited a on the open pull request's branch; testnet now edits a too.
mine=$(mb_human testnet a human)
mb_commit testnet "pr:12:gina" a 3
ck "new conflict: the step succeeds"   "$(mb_run testnet 42)" "0"
ck "new conflict: gated, then pushed" \
   "$(mb_order)" "gh label create|gh pr edit|gh pr ready|push|gh pr comment|"
ck "new conflict: back to draft"       "$(grep -c 'pr ready 42 --undo' "$mb_tmp/log")" "1"
ck "new conflict: keeps their commit"  "$(mb_has testnet "$mine")" "0"

# The pull request was closed, so the branch is rebuilt from staging, and the
# API refuses every lookup.
ck "lookups fail: the step succeeds" \
   "$(MB_LOOKUP_FAIL=1 mb_run testnet '')" "0"
ck "lookups fail: no review requested" "$(mb_reviewers)" ""
# Three new commits, none with a pull request found, so two lookups each.
ck "lookups fail: warned"              "$(grep -c '::warning::lookup failed' "$mb_tmp/out")" "6"
ck "closed: the old branch is replaced" "$(mb_has testnet "$mine")" "1"

# The pull request is closed again, and someone pushes to its branch after the
# run fetched it: the run fails rather than overwrite them.
cat > "$mb_tmp/race.sh" <<RACE
git -C "$mb_tmp/seed" fetch -q origin
git -C "$mb_tmp/seed" checkout -q -B late origin/ci/merge-testnet-into-staging
echo late > "$mb_tmp/seed/late"
git -C "$mb_tmp/seed" add late
git -C "$mb_tmp/seed" commit -q -m late
git -C "$mb_tmp/seed" push -q origin late:ci/merge-testnet-into-staging
RACE
mb_commit testnet "pr:15:kim" f 1
ck "race: the push is refused" \
   "$(MB_ON_PR_LIST="$mb_tmp/race.sh" mb_run testnet '')" "1"
ck "race: their commit is kept"        "$(mb_has testnet "$(mb_git rev-parse late)")" "0"

# #14 has twenty reviewers: fifteen are asked, the most involved first.
mb_commit mainnet "pr:14:jo" g 1
ck "many: the step succeeds"           "$(mb_run mainnet 43)" "0"
ck "many: at most fifteen"             "$(grep -c requested_reviewers "$mb_tmp/log")" "15"
ck "many: says so"                     "$(grep -c '::warning::requesting review from 15 of 21' "$mb_tmp/out")" "1"

echo "== merge-branches: the post-merge script =="
# The script records its arguments, counts what it can see of the token, then
# runs MB_HOOK. pinned and locked stand in for Cargo.toml and Cargo.lock.
mb_git checkout -q staging
mkdir -p "$mb_tmp/seed/.github"
cat > "$mb_tmp/seed/.github/post-merge" <<'HOOK'
#!/bin/bash
printf '%s\n' "$@" > "$MB_HOOK_ARGS"
{ env; git config --list
  printf 'protocol=https\nhost=github.com\n\n' | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false git credential fill 2>/dev/null
} | grep -c tok-SECRET > "$MB_HOOK_SEEN"
eval "${MB_HOOK:-}"
HOOK
chmod +x "$mb_tmp/seed/.github/post-merge"
mb_git add .github/post-merge; mb_git commit -q -m "post-merge script"
mb_base=$(mb_git rev-parse HEAD)
echo staging > "$mb_tmp/seed/pinned"; echo staging > "$mb_tmp/seed/locked"
mb_git add pinned locked; mb_git commit -q -m "staging pins"; mb_git push -q origin staging
mb_source() { # name -> a new source from before staging set pinned and locked
  mb_git checkout -q -b "$1" "$mb_base"; mb_git push -q origin "$1"
}
mb_hook() { # source  open-pr  hook-commands -> the job's exit code
  rm -f "$mb_tmp/hook-args" "$mb_tmp/hook-seen"
  MB_POST_MERGE=.github/post-merge MB_HOOK="$3" MB_HOOK_ARGS="$mb_tmp/hook-args" MB_HOOK_SEEN="$mb_tmp/hook-seen" \
    mb_run "$1" "$2"
}
mb_msg() { printf '%s\n' "$(git -C "$mb_tmp/origin.git" log -1 --format=%B "$(mb_tip "$1")")"; }
mb_body() { sed -n '/^gh pr \(create\|comment\)/,/^gh /p' "$mb_tmp/log"; }
mb_file() { git -C "$mb_tmp/origin.git" show "$(mb_tip "$1"):$2"; }

mb_source all; mb_commit all "pr:20:lee" pinned all; mb_commit all "pr:20:lee" locked all
ck "no input: the script does not run" "$(rm -f "$mb_tmp/hook-args"; MB_HOOK_ARGS="$mb_tmp/hook-args" MB_HOOK_SEEN=/dev/null mb_run all ''; if [ -e "$mb_tmp/hook-args" ]; then echo 0; else echo 1; fi)" "0
1"
ck "no input: a draft, as before"      "$(grep -c -- '--draft --label merge-conflict' "$mb_tmp/log")" "1"
git -C "$mb_tmp/origin.git" update-ref -d refs/heads/ci/merge-all-into-staging

ck "resolves all: the job succeeds" \
   "$(mb_hook all '' 'git checkout -q --ours pinned locked && git add pinned locked')" "0"
ck "resolves all: given the conflicts" "$(tr '\n' ' ' < "$mb_tmp/hook-args")" "locked pinned "
ck "resolves all: sees no token"       "$(cat "$mb_tmp/hook-seen")" "0"
ck "checkout keeps no credentials" "$(python3 -c "
import yaml
d = yaml.safe_load(open('$mb_wf'))
print(next(x for x in d['jobs']['merge']['steps'] if 'checkout' in x.get('uses', ''))['with'].get('persist-credentials'))")" "False"
# What git would send to GitHub, from the helper the merge step installed.
mb_cred() {
  printf 'protocol=https\nhost=github.com\n\n' |
    GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false git -C "$mb_tmp/work" credential fill 2>/dev/null | grep -c '^password=tok-SECRET$'
}
ck "resolves all: git has the token where GH_TOKEN is set" "$(GH_TOKEN=tok-SECRET mb_cred)" "1"
ck "resolves all: and not where it is not" "$(unset GH_TOKEN; mb_cred)" "0"
ck "resolves all: pushes, then opens"  "$(mb_order)" "push|gh pr create|"
ck "resolves all: not a draft"         "$(grep -c -- '--draft' "$mb_tmp/log")" "0"
ck "resolves all: keeps staging's pin" "$(mb_file all pinned)" "staging"
ck "resolves all: the commit names them" "$(mb_msg all | sed -n '/^Changed by `.github\/post-merge`:$/,$p' | tr '\n' '|')" \
   "Changed by \`.github/post-merge\`:|    locked|    pinned|"
ck "resolves all: the body names them" "$(mb_body | grep -c -e '^- `locked`$' -e '^- `pinned`$' -e 'Changed by `.github/post-merge`:')" "3"

ck "rerun: the script does not run"   "$(mb_hook all 42 'exit 1'; if [ -e "$mb_tmp/hook-args" ]; then echo 0; else echo 1; fi)" "0
1"

mb_source some; mb_commit some "pr:21:max" pinned some; mb_commit some "pr:21:max" locked some
ck "resolves some: the job succeeds" \
   "$(mb_hook some '' 'git checkout -q --ours pinned && git add pinned')" "0"
ck "resolves some: still a draft"      "$(grep -c -- '--draft --label merge-conflict' "$mb_tmp/log")" "1"
ck "resolves some: warns of the rest"  "$(mb_body | grep -c -e '^> - `locked`$' -e '^> - `pinned`$')" "1"
ck "resolves some: the commit" "$(mb_msg some | sed -n '/^Changed by/,$p' | tr '\n' '|')" \
   "Changed by \`.github/post-merge\`:|    pinned||Committed with these paths unresolved:|    locked|"

# The source moves pinned where staging did not touch it: a clean merge that
# the script undoes.
mb_git checkout -q -b clean staging; mb_git push -q origin clean
mb_commit clean "pr:22:noa" pinned moved; mb_commit clean "pr:22:noa" other 1
ck "edits a clean merge: the job succeeds" \
   "$(mb_hook clean '' 'git checkout -q HEAD -- pinned')" "0"
ck "edits a clean merge: given nothing" "$(cat "$mb_tmp/hook-args")" ""
ck "edits a clean merge: restored"     "$(mb_file clean pinned)" "staging"
ck "edits a clean merge: reported"     "$(mb_msg clean | sed -n '/^Changed by/,$p' | tr '\n' '|')" \
   "Changed by \`.github/post-merge\`:|    pinned|"
ck "edits a clean merge: not a draft"  "$(grep -c -- '--draft' "$mb_tmp/log")" "0"

ck "untouched: nothing reported" \
   "$(mb_commit clean "pr:23:ola" other 2; mb_hook clean 44 ':' >/dev/null; mb_body | grep -c 'Changed by')" "0"

mb_source fails; mb_commit fails "pr:24:pat" pinned fails
ck "fails: the job fails"              "$(mb_hook fails '' 'exit 3')" "1"
ck "fails: says so"                    "$(grep -c '::error::post-merge: .github/post-merge failed' "$mb_tmp/out")" "1"
ck "fails: nothing pushed or opened"   "$(cat "$mb_tmp/log")" ""
ck "commits: the job fails"            "$(mb_hook fails '' 'git add -A && git commit -q -m x')" "1"
ck "commits: says so"                  "$(grep -c 'committed, aborted or replaced the merge' "$mb_tmp/out")" "1"
ck "commits: nothing pushed or opened" "$(cat "$mb_tmp/log")" ""

ck "missing: the job fails" \
   "$(MB_POST_MERGE=.github/nope mb_run fails '')" "1"
ck "missing: says so" \
   "$(grep -c '::error::post-merge: .github/nope is not an executable file on staging' "$mb_tmp/out")" "1"
ck "missing: nothing pushed or opened" "$(cat "$mb_tmp/log")" ""
mb_git checkout -q staging; cp "$mb_tmp/seed/.github/post-merge" "$mb_tmp/seed/.github/plain"; chmod -x "$mb_tmp/seed/.github/plain"
mb_git add .github/plain; mb_git commit -q -m plain; mb_git push -q origin staging
ck "not executable: the job fails"     "$(MB_POST_MERGE=.github/plain mb_run fails '')" "1"

# Staged with its markers: no longer unmerged, but not resolved.
mb_source added; mb_commit added "pr:26:rio" pinned added
ck "stages markers: the job succeeds"   "$(mb_hook added '' 'git add pinned')" "0"
ck "stages markers: a draft"            "$(grep -c -- '--draft --label merge-conflict' "$mb_tmp/log")" "1"
ck "stages markers: the commit" "$(mb_msg added | sed -n '/^Changed by/,$p;/^Committed with/,$p' | tr '\n' '|')" \
   "Committed with these paths unresolved:|    pinned|"

mb_source githooks; mb_commit githooks "pr:29:uma" pinned githooks
ck "installs git hooks: the job succeeds" "$(mb_hook githooks '' 'for h in pre-push post-commit; do
    printf "#!/bin/sh\necho %s >> %s\n" "$h" "$MB_HOOK_ARGS.githooks" > ".git/hooks/$h"; chmod +x ".git/hooks/$h"
  done; git checkout -q --ours pinned && git add pinned')" "0"
ck "installs git hooks: none run"       "$(cat "$mb_tmp/hook-args.githooks" 2>/dev/null)" ""

mb_source moves; mb_commit moves "pr:30:val" pinned moves
ck "moves HEAD: the job fails"          "$(mb_hook moves '' 'git update-ref HEAD HEAD^')" "1"
ck "moves HEAD: says so"                "$(grep -c 'committed, aborted or replaced the merge' "$mb_tmp/out")" "1"
ck "moves HEAD: nothing pushed or opened" "$(cat "$mb_tmp/log")" ""

# Someone replaced the script on the open pull request's branch; staging's runs.
mb_hook all 42 'exit 0' >/dev/null
mb_human all .github/post-merge 'exit 7' >/dev/null
mb_commit all "pr:25:quinn" a all
ck "from the target: the job succeeds" "$(mb_hook all 42 ':')" "0"
ck "from the target: staging's ran"    "$(cat "$mb_tmp/hook-seen")" "0"

# The source edits a file staging deletes: a conflict without markers, kept
# by staging it. The name is not ASCII, which git quotes by default.
mb_git checkout -q staging; echo base > "$mb_tmp/seed/gône"; mb_git add gône; mb_git commit -q -m gône; mb_git push -q origin staging
mb_git checkout -q -b gone staging; mb_git push -q origin gone
mb_commit gone "pr:27:sam" gône kept
mb_commit staging "drop gône" gône -
ck "modify/delete: the job succeeds"    "$(mb_hook gone '' 'git add gône')" "0"
ck "modify/delete: given the name"      "$(cat "$mb_tmp/hook-args")" "gône"
ck "modify/delete: not a draft"         "$(grep -c -- '--draft' "$mb_tmp/log")" "0"
ck "modify/delete: named"               "$(mb_msg gone | sed -n '/^Changed by/,$p' | tr '\n' '|')" \
   "Changed by \`.github/post-merge\`:|    gône|"
ck "modify/delete: kept"                "$(mb_file gone gône)" "kept"
unset GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL
rm -rf "$mb_tmp"

echo "== bump-advisories: updating the crates =="
ba_tmp="$(mktemp -d)"; mkdir -p "$ba_tmp/bin"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$ba_tmp/gitconfig"
git config -f "$GIT_CONFIG_GLOBAL" user.name test
git config -f "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config -f "$GIT_CONFIG_GLOBAL" init.defaultBranch staging
# Each step's own run block, with the env its YAML and the workflow's give it.
cat > "$ba_tmp/step.py" <<'PYEOF'
import os, re, sys, yaml
wf, name, script = sys.argv[1:]
d = yaml.safe_load(open(wf))
st = next(x for x in d['jobs']['bump']['steps'] if x.get('name') == name)
vals = {'github.repository': 'o/r', 'inputs.target': 'staging', 'inputs.cargo-deny': '0.20.2', 'steps.app.outputs.token': 'tok-SECRET',
        'steps.app.outputs.app-slug': 'merge-bot', 'steps.bump.outputs.changed': os.environ.get('BA_CHANGED', '')}
def ref(m):
    r = m[1].strip()
    if r not in vals: sys.exit('unknown expression: ' + r)
    return vals[r]
for k, v in {**d['env'], **(st.get('env') or {})}.items():
    print(k + '=' + re.sub(r'\$\{\{(.*?)\}\}', ref, str(v)))
open(script, 'w').write(st['run'])
PYEOF
ba_step() { # step name, env assignments -> its exit code
  local name=$1 e; shift
  mapfile -t e < <(python3 "$ba_tmp/step.py" "$REPO/.github/workflows/bump-advisories.yml" "$name" "$ba_tmp/step.sh")
  (( ${#e[@]} )) || return 98
  ( cd "$ba_tmp/work" || exit 99
    env "${e[@]}" "$@" PATH="$ba_tmp/bin:$PATH" BA_LOG="$ba_tmp/log" BA_TMP="$ba_tmp" \
      GITHUB_SERVER_URL=https://github.com GITHUB_RUN_ID=1 GITHUB_WORKFLOW=w \
      RUNNER_TEMP="$ba_tmp/runner" GITHUB_OUTPUT="$ba_tmp/outputs" bash "$ba_tmp/step.sh" ) >> "$ba_tmp/out" 2>&1
}
# Three advisories on zip 8.6.0, which self_update pins, shaped as cargo-deny
# 0.20.2 reports them, after a log line and a warning that are not findings.
# `cargo update -p "$BA_FIX"` clears them. Every `cargo update -p NAME@VER`
# raises NAME's patch version and appends `# NAME@VER` to Cargo.lock, and
# `cargo deny --offline` fails until `cargo fetch` runs. With BA_FLIP, it also
# moves errno's and hyper-util's edges to the lower versions old-user holds, as
# cargo does to the dependencies of the crate it updates; with BA_RAISE, it
# raises socket2 0.6.5 to 0.6.6 first. `cargo metadata` drops the source from
# each entry, and moves BA_REJECT's edge to socket2 0.6.5 back to 0.5.10, as
# cargo does to an edge outside its range. `cargo metadata --locked` rejects
# any lockfile with BA_OFFLINE, as when a crate is missing offline. A check
# runs only offline and only once `cargo deny fetch db` has fetched the
# database, and each is counted in checks. `cargo deny fetch db` fails its
# first BA_DB_FAILS calls, and `cargo update` its first BA_UPDATE_FAILS.
cat > "$ba_tmp/bin/cargo" <<'CARGOEOF'
#!/bin/bash
fails() { # name, how many calls fail -> whether this call does
  echo >> "$BA_TMP/tries.$1"
  [ "$(wc -l < "$BA_TMP/tries.$1")" -le "${2:-0}" ] && echo "error: $1: network unreachable" >&2
}
case "$*" in
  "pkgid "*) ;;
  "deny fetch db")
    fails db "${BA_DB_FAILS:-}" && exit 1
    touch "$BA_TMP/db";;
  "update -p "*)
    fails update "${BA_UPDATE_FAILS:-}" && exit 1
    echo "$3" >> "$BA_LOG"
    n=${3%@*} v=${3#*@}
    sed -i "/^name = \"$n\"\$/,/^\$/s/^version = \"$v\"\$/version = \"${v%.*}.$(( ${v##*.} + 1 ))\"/" Cargo.lock
    [ -n "${BA_RAISE:-}" ] && sed -i '/^name = "socket2"$/{n;s/^version = "0.6.5"$/version = "0.6.6"/}' Cargo.lock
    [ -n "${BA_FLIP:-}" ] && sed -i -e '/^name = "errno"$/,/^$/s/"windows-sys 0.61.2"/"windows-sys 0.52.0"/' \
      -e '/^name = "hyper-util"$/,/^$/{s/"socket2 0.6.5"/"socket2 0.5.10"/;s/"windows-sys 0.61.2"/"windows-sys 0.52.0"/}' Cargo.lock
    printf '\n# %s\n' "$3" >> Cargo.lock
    touch "$BA_TMP/unfetched";;
  fetch) rm -f "$BA_TMP/unfetched";;
  "metadata --locked --offline --format-version 1"|"metadata --offline --format-version 1")
    [ -e "$BA_TMP/unfetched" ] && { echo "error: --offline was specified" >&2; exit 1; }
    [ -n "${BA_OFFLINE:-}" ] && { echo "error: no matching package named \`zip\` found" >&2; exit 1; }
    [ "$2" = --locked ] && exit 0
    sed -i 's/^ "\([^ "]* [^ "]*\) ([^)]*)",$/ "\1",/' Cargo.lock
    if [ -n "${BA_REJECT:-}" ]; then
      sed -i "/^name = \"$BA_REJECT\"\$/,/^\$/s/\"socket2 0.6.5\"/\"socket2 0.5.10\"/" Cargo.lock
    fi;;
  "deny --offline --format json check advisories")
    echo >> "$BA_TMP/checks"
    [ -e "$BA_TMP/db" ] || { echo "error: the advisory database was not fetched" >&2; exit 1; }
    [ -e "$BA_TMP/unfetched" ] \
      && { echo "error: failed to download \`$3\`: --offline was specified" >&2; exit 1; }
    [ -n "${BA_BROKEN:-}" ] && { echo "error: failed to load the advisory database" >&2; exit 1; }
    echo '{"type":"log","fields":{"level":"INFO","message":"fetching"}}' >&2
    echo '{"type":"diagnostic","fields":{"severity":"warning","code":"advisory-not-detected","message":"not encountered"}}' >&2
    [ -n "${BA_CLEAN:-}" ] && exit 0
    # Never fixed: on foo 1.0.0, which bar pins.
    [ -n "${BA_MIXED:-}" ] && jq -cn '{type: "diagnostic", fields: {severity: "error", code: "unmaintained",
      message: "foo", advisory: {id: "RUSTSEC-2026-0001", package: "foo", title: "foo"},
      graphs: [{Krate: {name: "foo", version: "1.0.0"}, parents: [{Krate: {name: "bar", version: "2.0.0"}}]}]}}' >&2
    grep -qxF "# ${BA_FIX:-}" Cargo.lock && exit "$([ -n "${BA_MIXED:-}" ] && echo 1 || echo 0)"
    for n in 7 8 9; do
      jq -cn --arg id "RUSTSEC-2026-036$n" '{type: "diagnostic", fields: {severity: "error", code: "vulnerability",
        message: " title \($id) ", advisory: {id: $id, package: "zip", title: " title \($id) "},
        graphs: [{Krate: {name: "zip", version: "8.6.0"}, parents: [{Krate: {name: "self_update", version: "1.3.0"}}]}]}}' >&2
    done
    exit 1;;
  *) echo "unexpected: cargo $*" >&2; exit 1;;
esac
CARGOEOF
# Each wait, logged instead of waited.
printf '#!/bin/sh\nprintf "%%s " "$1" >> %q\n' "$ba_tmp/sleeps" > "$ba_tmp/bin/sleep"
chmod +x "$ba_tmp/bin/cargo" "$ba_tmp/bin/sleep"
git init -q --bare "$ba_tmp/origin.git"
# A push is logged, and refused once while push-fails exists.
printf '#!/bin/sh\necho push >> %q\nrm %q 2>/dev/null && exit 1\nexit 0\n' "$ba_tmp/log" "$ba_tmp/push-fails" > "$ba_tmp/origin.git/hooks/pre-receive"
chmod +x "$ba_tmp/origin.git/hooks/pre-receive"
git init -q "$ba_tmp/seed"
reg='source = "registry+https://github.com/rust-lang/crates.io-index"'
cat > "$ba_tmp/seed/Cargo.lock" <<LOCKEOF
# This file is automatically @generated by Cargo.
# It is not intended for manual editing.
version = 4

[[package]]
name = "app"
version = "0.1.0"
dependencies = [
 "errno",
 "hyper-util",
 "old-user",
 "self_update",
]

[[package]]
name = "errno"
version = "0.3.14"
$reg
dependencies = [
 "windows-sys 0.61.2",
]

[[package]]
name = "hyper-util"
version = "0.1.20"
$reg
dependencies = [
 "socket2 0.6.5",
 "windows-sys 0.61.2",
]

[[package]]
name = "old-user"
version = "1.0.0"
$reg
dependencies = [
 "socket2 0.5.10",
 "windows-sys 0.52.0",
]

[[package]]
name = "self_update"
version = "1.3.0"
$reg
dependencies = [
 "zip",
]

[[package]]
name = "socket2"
version = "0.5.10"
$reg

[[package]]
name = "socket2"
version = "0.6.5"
$reg

[[package]]
name = "windows-sys"
version = "0.52.0"
$reg

[[package]]
name = "windows-sys"
version = "0.61.2"
$reg

[[package]]
name = "zip"
version = "8.6.0"
$reg
LOCKEOF
git -C "$ba_tmp/seed" add Cargo.lock; git -C "$ba_tmp/seed" commit -q -m base
git -C "$ba_tmp/seed" push -q "$ba_tmp/origin.git" staging
ba_bump() { # env assignments -> the step's exit code
  rm -rf "$ba_tmp/work" "$ba_tmp/runner" "$ba_tmp/unfetched" "$ba_tmp/db" "$ba_tmp"/tries.*; mkdir "$ba_tmp/runner"
  git clone -q --branch staging "$ba_tmp/origin.git" "$ba_tmp/work"
  : > "$ba_tmp/log"; : > "$ba_tmp/outputs"; : > "$ba_tmp/out"; : > "$ba_tmp/checks"; : > "$ba_tmp/sleeps"
  ba_step "Update the crates with advisories" "$@"
  echo "$?"
}
ba_sleeps() { cat "$ba_tmp/sleeps"; }
ba_ids() { cut -f1 "$ba_tmp/runner/bump-advisories/$1" | tr '\n' ' '; }
ba_out() { tr '\n' '|' < "$ba_tmp/runner/bump-advisories/$1"; }
ba_deps() { sed -n "/^name = \"$1\"\$/,/^\$/s/^ \"\(.*\)\",\$/\1/p" "${2:-$ba_tmp/work/Cargo.lock}" | tr '\n' '|'; }
ba_all="RUSTSEC-2026-0367 RUSTSEC-2026-0368 RUSTSEC-2026-0369 "
ck "clean: the step succeeds"        "$(ba_bump BA_CLEAN=1)" "0"
ck "clean: nothing updated"          "$(cat "$ba_tmp/log")" ""
ck "parent fix: the step succeeds"   "$(ba_bump BA_FIX=self_update@1.3.0)" "0"
ck "parent fix: crate, then parent"  "$(tr '\n' ' ' < "$ba_tmp/log")" "zip@8.6.0 self_update@1.3.0 "
ck "parent fix: all fixed"           "$(ba_ids fixed)" "$ba_all"
ck "parent fix: none left"           "$(ba_ids after)" ""
ck "parent fix: Cargo.lock changed"  "$(cat "$ba_tmp/outputs")" "changed=true"
ck "crate fix: the step succeeds"    "$(ba_bump BA_FIX=zip@8.6.0)" "0"
ck "crate fix: parents untouched"    "$(tr '\n' ' ' < "$ba_tmp/log")" "zip@8.6.0 "
ck "unfixable: the step succeeds"    "$(ba_bump BA_FIX=nothing)" "0"
ck "unfixable: none fixed"           "$(ba_ids fixed)" ""
ck "unfixable: all left"             "$(ba_ids after)" "$ba_all"
ck "unfixable: Cargo.lock unchanged" "$(cat "$ba_tmp/outputs")" ""
# Before, then after each of the two updates: a check that finds
# advisories exits 1, and is not run again.
ck "unfixable: each check runs once" "$(wc -l < "$ba_tmp/checks") $(ba_sleeps)" "3 "
ck "mixed: the step succeeds"        "$(ba_bump BA_FIX=zip@8.6.0 BA_MIXED=1)" "0"
ck "mixed: zip fixed"                "$(ba_ids fixed)" "$ba_all"
ck "mixed: foo left"                 "$(ba_ids after)" "RUSTSEC-2026-0001 "
ck "mixed: only the fix is kept"    "$(tr '\n' ' ' < "$ba_tmp/log"; sed -n 's/^# \([^ ]*@[^ ]*\)$/\1/p' "$ba_tmp/work/Cargo.lock" | tr '\n' ' ')" \
   "foo@1.0.0 zip@8.6.0 bar@2.0.0 zip@8.6.0 "
ck "mixed: the changes"             "$(ba_out changes)" '- `zip` 8.6.0 → 8.6.1|'
ck "flip: the step succeeds"         "$(ba_bump BA_FIX=zip@8.6.0 BA_FLIP=1)" "0"
ck "flip: errno is repaired"         "$(ba_deps errno)" "windows-sys 0.61.2|"
ck "flip: hyper-util is repaired"    "$(ba_deps hyper-util)" "socket2 0.6.5|windows-sys 0.61.2|"
ck "flip: old-user is untouched"     "$(ba_deps old-user)" "socket2 0.5.10|windows-sys 0.52.0|"
ck "flip: only zip changed"          "$(ba_out changes)" '- `zip` 8.6.0 → 8.6.1|'
ck "flip: no downgrades"             "$(ba_out downgrades)" ""
ck "raised: the step succeeds"       "$(ba_bump BA_FIX=zip@8.6.0 BA_FLIP=1 BA_RAISE=1)" "0"
ck "raised: to the version above"    "$(ba_deps hyper-util)" "socket2 0.6.6|windows-sys 0.61.2|"
ck "raised: socket2 is a change"     "$(ba_out changes)" '- `socket2` 0.6.5 → 0.6.6|- `zip` 8.6.0 → 8.6.1|'
ck "raised: no downgrades"           "$(ba_out downgrades)" ""
ck "rejected: the step succeeds"     "$(ba_bump BA_FIX=zip@8.6.0 BA_FLIP=1 BA_REJECT=hyper-util)" "0"
ck "rejected: errno is repaired"     "$(ba_deps errno)" "windows-sys 0.61.2|"
ck "rejected: only its socket2 edge" "$(ba_deps hyper-util)" "socket2 0.5.10|windows-sys 0.61.2|"
ck "rejected: the downgrades"        "$(ba_out downgrades)" \
   '- `hyper-util 0.1.20` depends on `socket2` 0.5.10, not 0.6.5|'
ck "rejected: are changes too"       "$(grep -c hyper-util "$ba_tmp/runner/bump-advisories/changes")" "1"
ck "rejected: still fixed"           "$(ba_ids fixed)" "$ba_all"
ck "rejected: cargo's move is shown" "$(grep -c "^cargo resolves hyper-util 0.1.20's socket2 to 0.5.10, not 0.6.5" "$ba_tmp/out")" "2"
ck "cargo fails anyway: the step succeeds" "$(ba_bump BA_FIX=zip@8.6.0 BA_FLIP=1 BA_OFFLINE=1)" "0"
ck "cargo fails anyway: it says why" "$(for m in '^error: no matching package' '^cargo metadata --locked --offline fails' '^::warning::lock.py repair failed after cargo update -p zip@8.6.0,'; do grep -q "$m" "$ba_tmp/out" && printf y; done)" "yyy"
ck "cargo fails anyway: zip stays"   "$(git -C "$ba_tmp/work" diff --quiet -- Cargo.lock; echo $?)" "0"
ck "cargo fails anyway: all left"    "$(ba_ids after)" "$ba_all"
ck "broken cargo deny fails"         "$(ba_bump BA_BROKEN=1)" "1"
ck "broken: nothing updated"         "$(cat "$ba_tmp/log")" ""
ck "broken: checked once, no retry"  "$(wc -l < "$ba_tmp/checks") $(ba_sleeps)" "1 "
# The network: the database's fetch and `cargo update` are tried three times.
ck "db fails twice: the step succeeds" "$(ba_bump BA_FIX=nothing BA_DB_FAILS=2)" "0"
ck "db fails twice: 10 s, then 30 s" "$(ba_sleeps)" "10 30 "
ck "db fails twice: the same findings" "$(ba_ids after)" "$ba_all"
ck "db fails twice: each check once" "$(wc -l < "$ba_tmp/checks")" "3"
ck "db fails three times: fails"     "$(ba_bump BA_FIX=nothing BA_DB_FAILS=3)" "1"
ck "db fails three times: no check"  "$(wc -l < "$ba_tmp/checks") $(ba_sleeps)$(cat "$ba_tmp/log")" "0 10 30 "
ck "update fails once: succeeds"     "$(ba_bump BA_FIX=self_update@1.3.0 BA_UPDATE_FAILS=1)" "0"
ck "update fails once: the same fix" "$(tr '\n' ' ' < "$ba_tmp/log")$(ba_ids fixed)$(ba_sleeps)" "zip@8.6.0 self_update@1.3.0 ${ba_all}10 "
ck "update fails once: it says so"   "$(grep -c '^::warning::cargo update -p zip@8.6.0 exited 1; trying again in 10 s' "$ba_tmp/out")" "1"

echo "== bump-advisories: the pull request and the issue =="
# BA_PR and BA_ISSUE are the open pull request and issue, BA_SHA the blob the
# pull request's branch holds as Cargo.lock, BA_OLD the issue's body. The
# branch's tip is the bot's commit, or one BA_HUMAN wrote or BA_COMMITTER
# rewrote, when set; BA_COMMENTS is a file holding the pull request's one
# comment. Writes are logged, and each --body is kept as body.<command>.
# The first call that starts with BA_GH_FLAKY fails, and every call that
# starts with BA_GH_DOWN. A write that is
# BA_GH_LOST, such as "pr create", is done and then fails, as when GitHub
# does it and the answer is lost.
cat > "$ba_tmp/bin/gh" <<'GHEOF'
#!/bin/bash
[ "${GH_TOKEN:-}" = tok-SECRET ] || { echo "gh without the app token: gh $*" >&2; exit 1; }
if [ -n "${BA_GH_FLAKY:-}" ] && [[ "$*" == "$BA_GH_FLAKY"* ]] && [ ! -e "$BA_TMP/flaked" ]; then
  touch "$BA_TMP/flaked"; echo "HTTP 502: Bad Gateway" >&2; exit 1
fi
[ -z "${BA_GH_DOWN:-}" ] || [[ "$*" != "$BA_GH_DOWN"* ]] || { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
jq_arg() { local prev=; for a in "$@"; do [ "$prev" = --jq ] && { echo "$a"; return; }; prev=$a; done; }
case "$*" in
  "pr list --head ci/bump-advisories-into-staging --base staging "*)
    jq -n --arg n "${BA_PR:-}" '[{number: 99, isCrossRepository: true}] + [$n | select(. != "") | {number: tonumber, isCrossRepository: false}]' \
      | jq -r "$(jq_arg "$@")";;
  "api repos/o/r/contents/Cargo.lock?ref=ci/bump-advisories-into-staging "*) echo "${BA_SHA:-}";;
  "api repos/o/r/commits/ci/bump-advisories-into-staging "*)
    jq -n --arg h "${BA_HUMAN:-}" --arg c "${BA_COMMITTER:-}" '{sha: "b",
      author: {login: (if $h != "" then $h else "merge-bot[bot]" end)},
      committer: {login: (if $h != "" then "web-flow" elif $c != "" then $c else "merge-bot[bot]" end)}}' \
      | jq -r "$(jq_arg "$@")";;
  "api repos/o/r/issues/5/comments --paginate "*)
    jq -n --rawfile b "${BA_COMMENTS:-/dev/null}" '[{body: "looks good"}] + [$b | select(. != "") | {body: .}]' \
      | jq -r "$(jq_arg "$@")"
    # Later pages, more than a pipe holds, still unread when a reader has its match.
    seq 100000;;
  "api users/"*) echo 12345;;
  "issue list --label cargo-advisories "*)
    jq -n --arg n "${BA_ISSUE:-}" '[{number: 98, title: "cargo deny advisories on mainnet"}]
      + [$n | select(. != "") | {number: tonumber, title: "cargo deny advisories on staging"}]' \
      | jq -r "$(jq_arg "$@")";;
  "issue view"*) cat "$BA_OLD";;
  "pr create"*|"pr edit"*|"pr close"*|"pr comment"*|"label create"*|"issue create"*|"issue edit"*|"issue comment"*|"issue close"*)
    echo "gh $1 $2" >> "$BA_LOG"
    prev=; for a in "$@"; do [ "$prev" = --body ] && printf '%s\n' "$a" > "$BA_TMP/body.$1-$2"; prev=$a; done
    [ "$1 $2" != "${BA_GH_LOST:-}" ] || { echo "HTTP 502: Bad Gateway" >&2; exit 1; };;
  *) echo "unexpected: gh $*" >&2; exit 1;;
esac
GHEOF
chmod +x "$ba_tmp/bin/gh"
ba_publish() { # env assignments -> the step's exit code
  : > "$ba_tmp/log"; : > "$ba_tmp/sleeps"; rm -f "$ba_tmp"/body.* "$ba_tmp/flaked"
  BA_CHANGED="$(sed -n 's/^changed=//p' "$ba_tmp/outputs")" \
    ba_step "Open, update or close the pull request and the issue" "$@"
  echo "$?"
}
ba_log() { tr '\n' '|' < "$ba_tmp/log"; }
ba_branch() { git -C "$ba_tmp/origin.git" show "ci/bump-advisories-into-staging:$1"; }
ba_bump BA_FIX=self_update@1.3.0 >/dev/null
ck "fixed: the step succeeds"        "$(ba_publish)" "0"
ck "fixed: pushes, then opens"       "$(ba_log)" "push|gh pr create|"
ck "fixed: the branch holds the fix" "$(ba_branch Cargo.lock | tail -1)" "# self_update@1.3.0"
ck "fixed: the body lists the changes" "$(grep -cxF -- '- `self_update` 1.3.0 → 1.3.1' "$ba_tmp/body.pr-create")" "1"
ck "fixed: no downgrades to report"  "$(grep -c 'could not move them back' "$ba_tmp/body.pr-create")" "0"
ck "fixed: the body names them"      "$(grep -c '^- \[RUSTSEC-2026-036[789]\](https://rustsec.org/advisories/RUSTSEC-2026-036[789].html) in `zip 8.6.0`: title RUSTSEC' "$ba_tmp/body.pr-create")" "3"
ck "fixed: so does the commit"       "$(git -C "$ba_tmp/origin.git" log -1 --format=%B ci/bump-advisories-into-staging | grep -c '^- \[RUSTSEC')" "3"
# Each run starts from a fresh checkout, as on a runner.
ba_fixed() { ba_bump BA_FIX=self_update@1.3.0 >/dev/null; git -C "$ba_tmp/work" hash-object Cargo.lock; }
# The same, with the pull request's branch gone, so the push is not a no-op.
ba_unpushed() { ba_fixed >/dev/null; git -C "$ba_tmp/origin.git" update-ref -d refs/heads/ci/bump-advisories-into-staging; }
ck "same lock: does nothing"         "$(ba_publish BA_PR=5 BA_SHA="$(ba_fixed)")$(ba_log)" "0"
ba_unpushed
ck "new lock: pushes, then edits"    "$(ba_publish BA_PR=5 BA_SHA=0123)$(ba_log)" "0push|gh pr edit|"
ba_unpushed
ck "a fork's pull request is not ours" "$(ba_publish)$(ba_log)" "0push|gh pr create|"
ba_fixed >/dev/null
ck "a human's commit: comments instead" "$(ba_publish BA_PR=5 BA_SHA=0123 BA_HUMAN=alice)$(ba_log)" "0gh pr comment|"
ck "the comment lists the changes"   "$(grep -cxF -- '- `self_update` 1.3.0 → 1.3.1' "$ba_tmp/body.pr-comment")" "1"
cp "$ba_tmp/body.pr-comment" "$ba_tmp/comment"
ck "the same result: no comment"     "$(ba_publish BA_PR=5 BA_SHA=0123 BA_HUMAN=alice BA_COMMENTS="$ba_tmp/comment")$(ba_log)" "0"
sed 's/bump-advisories: [0-9a-f]*/bump-advisories: 0123/' "$ba_tmp/comment" > "$ba_tmp/old"
ck "a new result: comments again"    "$(ba_publish BA_PR=5 BA_SHA=0123 BA_HUMAN=alice BA_COMMENTS="$ba_tmp/old")$(ba_log)" "0gh pr comment|"
ck "a rewritten commit: comments too" "$(ba_publish BA_PR=5 BA_SHA=0123 BA_COMMITTER=alice)$(ba_log)" "0gh pr comment|"
ck "the same lock: no comment either" "$(ba_publish BA_PR=5 BA_SHA="$(git -C "$ba_tmp/work" hash-object Cargo.lock)" BA_HUMAN=alice)$(ba_log)" "0"
ba_bump BA_FIX=zip@8.6.0 BA_FLIP=1 BA_REJECT=hyper-util >/dev/null
ck "rejected: the step succeeds"     "$(ba_publish)" "0"
ck "rejected: the body warns"        "$(grep -c '^- `hyper-util 0.1.20` depends on' "$ba_tmp/body.pr-create")" "2"
ck "rejected: in its own list"       "$(sed -n '/could not move them back/,/^Opened by/p' "$ba_tmp/body.pr-create" | grep -c '^- ')" "1"
ck "rejected: then a blank line"    "$(grep -B1 "^Opened by" "$ba_tmp/body.pr-create" | head -1)" ""

ba_bump BA_FIX=nothing >/dev/null
ck "unfixable: closes, then opens an issue" "$(ba_publish BA_PR=5)$(ba_log)" "0gh pr close|gh label create|gh issue create|"
ck "unfixable: the issue names them" "$(grep -c '^- \[RUSTSEC' "$ba_tmp/body.issue-create")" "3"
cp "$ba_tmp/body.issue-create" "$ba_tmp/issue"
cp "$ba_tmp/issue" "$ba_tmp/old"
ck "same issue: no edit"             "$(ba_publish BA_ISSUE=3 BA_OLD="$ba_tmp/old")$(ba_log)" "0gh label create|"
grep -v 0369 "$ba_tmp/issue" > "$ba_tmp/old"
ck "a new one: edits, and comments"  "$(ba_publish BA_ISSUE=3 BA_OLD="$ba_tmp/old")$(ba_log)" "0gh label create|gh issue edit|gh issue comment|"
ck "the comment names only it"       "$(grep -c '^- \[RUSTSEC-2026-0369\]' "$ba_tmp/body.issue-comment"); $(grep -c '^- ' "$ba_tmp/body.issue-comment")" "1; 1"
sed 's/zip 8.6.0/zip 8.5.0/' "$ba_tmp/issue" > "$ba_tmp/old"
ck "a new version: edits, no comment" "$(ba_publish BA_ISSUE=3 BA_OLD="$ba_tmp/old")$(ba_log)" "0gh label create|gh issue edit|"

ba_bump BA_CLEAN=1 >/dev/null
ck "clean: closes both"              "$(ba_publish BA_PR=5 BA_ISSUE=3)$(ba_log)" "0gh pr close|gh issue close|"
ck "clean: neither, nothing"         "$(ba_publish)$(ba_log)" "0"
ck "clean, a human's commit: open"   "$(ba_publish BA_PR=5 BA_HUMAN=alice)$(ba_log)" "0gh pr comment|"
ck "clean: the comment says why"     "$(grep -c 'no longer needs this update' "$ba_tmp/body.pr-comment")" "1"
cp "$ba_tmp/body.pr-comment" "$ba_tmp/comment"
ck "clean, commented: nothing"       "$(ba_publish BA_PR=5 BA_HUMAN=alice BA_COMMENTS="$ba_tmp/comment")$(ba_log)" "0"

# Cases from above, with one call failing once. A read, a push, or a write
# that sets a value is tried again, and the result is the same.
ck "comments unread once: nothing"   "$(ba_publish BA_PR=5 BA_HUMAN=alice BA_COMMENTS="$ba_tmp/comment" BA_GH_FLAKY='api repos/o/r/issues/5/comments')$(ba_log)$(ba_sleeps)" "010 "
# Read as nobody's, the branch would be closed.
ck "the tip unread once: still theirs" "$(ba_publish BA_PR=5 BA_HUMAN=alice BA_GH_FLAKY='api repos/o/r/commits/')$(ba_log)$(ba_sleeps)" "0gh pr comment|10 "
ba_fixed >/dev/null
ck "pr list fails once: opens one"   "$(ba_publish BA_GH_FLAKY='pr list')$(ba_log)$(ba_sleeps)" "0push|gh pr create|10 "
ba_unpushed; touch "$ba_tmp/push-fails"
ck "a push refused once: pushes again" "$(ba_publish)$(ba_log)$(ba_sleeps)" "0push|push|gh pr create|10 "
ck "the lock unread once: no change" "$(ba_publish BA_PR=5 BA_SHA="$(git -C "$ba_tmp/work" hash-object Cargo.lock)" BA_GH_FLAKY='api repos/o/r/contents/')$(ba_log)$(ba_sleeps)" "010 "
ba_unpushed
ck "an edit fails once: edits again" "$(ba_publish BA_PR=5 BA_SHA=0123 BA_GH_FLAKY='pr edit')$(ba_log)$(ba_sleeps)" "0push|gh pr edit|10 "
# A write that adds something is done once, and its failure fails the run.
ba_unpushed
ck "pr create lost: not repeated"    "$(ba_publish BA_GH_LOST='pr create')$(ba_log)$(ba_sleeps)" "1push|gh pr create|"
ck "pr comment lost: not repeated"   "$(ba_publish BA_PR=5 BA_SHA=0123 BA_HUMAN=alice BA_GH_LOST='pr comment')$(ba_log)$(ba_sleeps)" "1gh pr comment|"
ba_bump BA_FIX=nothing >/dev/null
grep -v 0369 "$ba_tmp/issue" > "$ba_tmp/old"
for c in 'issue list' 'label create' 'issue view' 'issue edit'; do
  ck "$c fails once: the same"       "$(ba_publish BA_ISSUE=3 BA_OLD="$ba_tmp/old" BA_GH_FLAKY="$c")$(ba_log)$(ba_sleeps)" "0gh label create|gh issue edit|gh issue comment|10 "
done
ck "issue comment lost: not repeated" "$(ba_publish BA_ISSUE=3 BA_OLD="$ba_tmp/old" BA_GH_LOST='issue comment')$(ba_log)$(ba_sleeps)" "1gh label create|gh issue edit|gh issue comment|"
ck "issue create lost: not repeated" "$(ba_publish BA_GH_LOST='issue create')$(ba_log)$(ba_sleeps)" "1gh label create|gh issue create|"
ck "pr close lost: not repeated"     "$(ba_publish BA_PR=5 BA_GH_LOST='pr close')$(ba_log)$(ba_sleeps)" "1gh pr close|"
ba_bump BA_CLEAN=1 >/dev/null
# A read that fails every time fails the run before it writes: neither an
# empty tip, an empty lock nor an empty App id is taken as an answer.
ck "the tip unreadable: fails, no close" "$(ba_publish BA_PR=5 BA_HUMAN=alice BA_GH_DOWN='api repos/o/r/commits/')$(ba_log)$(ba_sleeps)" "110 30 "
ba_fixed >/dev/null
ck "the tip unreadable: no push"     "$(ba_publish BA_PR=5 BA_SHA=0123 BA_HUMAN=alice BA_GH_DOWN='api repos/o/r/commits/')$(ba_log)" "1"
ck "the lock unreadable: no push"    "$(ba_publish BA_PR=5 BA_GH_DOWN='api repos/o/r/contents/')$(ba_log)" "1"
ck "the App id unreadable: no push"  "$(ba_publish BA_GH_DOWN='api users/')$(ba_log)" "1"
ba_bump BA_CLEAN=1 >/dev/null
ck "issue close lost: not repeated"  "$(ba_publish BA_ISSUE=3 BA_GH_LOST='issue close')$(ba_log)$(ba_sleeps)" "1gh issue close|"

# `retry` itself: the same in each step that has one, and run here against a
# command that fails its first $1 calls with exit 7.
for st in "Install cargo-deny and the toolchain" "Update the crates with advisories" \
          "Open, update or close the pull request and the issue"; do
  python3 "$ba_tmp/step.py" "$REPO/.github/workflows/bump-advisories.yml" "$st" "$ba_tmp/step.sh" > /dev/null
  sed -n '/^retry() {$/,/^}$/p' "$ba_tmp/step.sh" > "$ba_tmp/retry.${st%% *}"
done
ck "retry: the same in three steps" "$(for f in "$ba_tmp"/retry.*; do [ -s "$f" ] && cksum < "$f"; done | sort | uniq -c | awk '{ print $1 }')" "3"
printf '#!/bin/sh\necho >> %q\n[ "$(wc -l < %q)" -gt "$1" ] || exit 7\n' "$ba_tmp/calls" "$ba_tmp/calls" > "$ba_tmp/bin/flaky"
chmod +x "$ba_tmp/bin/flaky"
ba_retry() { # failures -> the script's exit code, the calls, the waits
  : > "$ba_tmp/calls"; : > "$ba_tmp/sleeps"
  local f; f=$(ls "$ba_tmp"/retry.* | head -1)
  PATH="$ba_tmp/bin:$PATH" bash -c 'set -euo pipefail; . "$1"; retry flaky "$2"; echo after' _ "$f" "$1" > /dev/null 2>&1
  echo "$? $(wc -l < "$ba_tmp/calls") $(ba_sleeps)"
}
ck "retry: passes at once"           "$(ba_retry 0)" "0 1 "
ck "retry: fails twice, then passes" "$(ba_retry 2)" "0 3 10 30 "
ck "retry: fails three times: exit 7" "$(ba_retry 3)" "7 3 10 30 "
# ci.yml's credential-helper job checks merge-branches.yml's copy.
ck "the same credential helper"      "$(grep -h -E "^ *helper='" "$REPO"/.github/workflows/{merge-branches,bump-advisories,mirror-branches}.yml "$REPO"/.github/actions/bump-pr/action.yml | sed 's/^ *//' | sort -u | wc -l)" "1"

unset GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL
rm -rf "$ba_tmp"

echo "== bump-advisories: lock.py on real lockfiles =="
# The step's own lock.py, cut from its heredoc.
lk_tmp="$(mktemp -d)"
python3 -c "
import yaml
d = yaml.safe_load(open('$REPO/.github/workflows/bump-advisories.yml'))
st = next(x for x in d['jobs']['bump']['steps'] if x.get('name') == 'Update the crates with advisories')
open('$lk_tmp/run.sh', 'w').write(st['run'])
"
sed -n "/^cat > \"\$dir\/lock.py\" <<'PY'\$/,/^PY\$/p" "$lk_tmp/run.sh" | sed '1d;$d' > "$lk_tmp/lock.py"
ck "lock.py is extracted"            "$(grep -c '^def \(repair\|report\)(' "$lk_tmp/lock.py")" "2"
# A Cargo.lock as cargo writes it: one "name version [entry,entry...]" per
# package, in cargo's order. The first is the workspace's own package.
lk_lock() {
  local spec n v d src=
  printf '# This file is automatically @generated by Cargo.\n# It is not intended for manual editing.\nversion = 4\n'
  for spec in "$@"; do
    read -r n v d <<< "$spec"
    printf '\n[[package]]\nname = "%s"\nversion = "%s"\n%s' "$n" "$v" "$src"
    src='source = "registry+https://github.com/rust-lang/crates.io-index"'$'\n'
    [ -z "$d" ] || { echo 'dependencies = ['; tr , '\n' <<< "$d" | sed 's/.*/ "&",/'; echo ']'; }
  done
}
lk_report() { # lockfile, base lockfile -> changes|downgrades
  rm -rf "$lk_tmp/r"; mkdir "$lk_tmp/r"; cp "$1" "$lk_tmp/r/Cargo.lock"
  ( cd "$lk_tmp/r" && python3 "$lk_tmp/lock.py" report "$2" changes downgrades ) || echo "report failed"
  printf '%s#%s' "$(tr '\n' '|' < "$lk_tmp/r/changes")" "$(tr '\n' '|' < "$lk_tmp/r/downgrades")"
}
lk_lock "app 0.1.0 hyper-util,old-user" "hyper-util 0.1.20 socket2 0.6.5" "old-user 1.0.0 socket2 0.5.10" \
        "socket2 0.5.10" "socket2 0.6.5" > "$lk_tmp/base.lock"
# cargo relocked hyper-util to socket2 0.5.10, and dropped 0.6.5.
lk_lock "app 0.1.0 hyper-util,old-user" "hyper-util 0.1.20 socket2" "old-user 1.0.0 socket2" \
        "socket2 0.5.10" > "$lk_tmp/gone.lock"
ck "report: down from a version gone" "$(lk_report "$lk_tmp/gone.lock" "$lk_tmp/base.lock")" \
   '- `hyper-util 0.1.20` depends on `socket2` 0.5.10, not 0.6.5|- `socket2` 0.6.5 removed|#- `hyper-util 0.1.20` depends on `socket2` 0.5.10, not 0.6.5|'
# cargo raised socket2 0.6.5 to 0.6.6: a change, listed once.
lk_lock "app 0.1.0 hyper-util,old-user" "hyper-util 0.1.20 socket2 0.6.6" "old-user 1.0.0 socket2 0.5.10" \
        "socket2 0.5.10" "socket2 0.6.6" > "$lk_tmp/up.lock"
ck "report: up to a new version"     "$(lk_report "$lk_tmp/up.lock" "$lk_tmp/base.lock")" \
   '- `socket2` 0.6.5 → 0.6.6|#'
# cargo replaced socket2 0.6.5 with 0.5.10: one downgrade line, not one per user.
lk_lock "app 0.1.0 hyper-util" "hyper-util 0.1.20 socket2" "socket2 0.6.5" > "$lk_tmp/one.lock"
lk_lock "app 0.1.0 hyper-util" "hyper-util 0.1.20 socket2" "socket2 0.5.10" > "$lk_tmp/one-down.lock"
ck "report: one version replaced"    "$(lk_report "$lk_tmp/one-down.lock" "$lk_tmp/one.lock")" \
   '- `socket2` 0.6.5 → 0.5.10|#- `socket2` 0.6.5 → 0.5.10|'

# `repair` asks real cargo, offline, about a workspace whose crates.io is a
# directory of empty crates. CARGO_HOME is empty, so no user config applies.
lk_ws="$lk_tmp/ws"
mkdir -p "$lk_ws/.cargo" "$lk_ws/app/src" "$lk_tmp/home"
: > "$lk_ws/app/src/lib.rs"
printf '[workspace]\nmembers = ["app"]\nresolver = "2"\n' > "$lk_ws/Cargo.toml"
printf '[source.crates-io]\nreplace-with = "v"\n\n[source.v]\ndirectory = "vendor"\n' > "$lk_ws/.cargo/config.toml"
lk_crate() { # name version [dependency line...]
  local d="$lk_ws/vendor/$1-$2"
  mkdir -p "$d/src"; : > "$d/src/lib.rs"
  printf '{"files":{},"package":null}' > "$d/.cargo-checksum.json"
  printf '[package]\nname = "%s"\nversion = "%s"\nedition = "2021"\n\n[dependencies]\n' "$1" "$2" > "$d/Cargo.toml"
  shift 2; printf '%s\n' "$@" >> "$d/Cargo.toml"
}
lk_crate libc 0.2.0
lk_crate socket2 0.5.10 'libc = "0.2"'
for v in 0.6.5 0.6.6 0.7.0 0.7.1-beta.1 0.8.0; do lk_crate socket2 "$v"; done
lk_crate beta-user 1.0.0 'socket2 = "=0.7.1-beta.1"'
lk_crate eight-user 1.0.0 'socket2 = "0.8"'
lk_crate five-user 1.0.0 'socket2 = "0.5"'
lk_crate wide-user 1.0.0 'socket2 = ">=0.5, <0.9"'
lk_crate hyper-util 0.1.20 'socket2 = ">=0.5, <0.7"'
lk_crate quinn 0.11.0 'socket2 = ">=0.5, <0.7"'
lk_crate tokio 1.0.0 'socket2 = "0.6"'
lk_crate mio 1.0.0 'socket2 = "0.7"'
lk_crate old-user 1.0.0 'hyper-util = "0.1"' 'quinn = "0.11"' 'socket2 = "0.5"'
lk_crate old-user 1.0.1 'hyper-util = "0.1"' 'quinn = "0.11"'
lk_cargo() { ( cd "$lk_ws" && CARGO_HOME="$lk_tmp/home" CARGO_NET_OFFLINE=true cargo "$@" ); }
lk_repair() { # base lockfile, the lockfile cargo update wrote, app's dependencies -> exit code
  printf '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2021"\n\n[dependencies]\n' > "$lk_ws/app/Cargo.toml"
  printf '%s = "*"\n' "${@:3}" >> "$lk_ws/app/Cargo.toml"
  cp "$2" "$lk_ws/Cargo.lock"
  ( cd "$lk_ws" && CARGO_HOME="$lk_tmp/home" CARGO_NET_OFFLINE=true python3 "$lk_tmp/lock.py" repair "$1" ) > "$lk_tmp/out" 2>&1
  echo "$?"
}
lk_deps() { ba_deps "$1" "$lk_ws/Cargo.lock"; }
ck "cargo is on PATH"                "$(command -v cargo >/dev/null && echo yes)" "yes"

# cargo raised tokio's socket2 0.6.5 to 0.6.6 and relocked hyper-util to
# 0.5.10. 0.7.0 is locked too, for mio, but is outside hyper-util's range.
lk_lock "app 0.1.0 mio,old-user,tokio" "hyper-util 0.1.20 socket2 0.6.5" "libc 0.2.0" "mio 1.0.0 socket2 0.7.0" \
        "old-user 1.0.0 hyper-util,quinn,socket2 0.5.10" "quinn 0.11.0 socket2 0.6.5" \
        "socket2 0.5.10 libc" "socket2 0.6.5" "socket2 0.7.0" "tokio 1.0.0 socket2 0.6.5" > "$lk_tmp/base.lock"
lk_lock "app 0.1.0 mio,old-user,tokio" "hyper-util 0.1.20 socket2 0.5.10" "libc 0.2.0" "mio 1.0.0 socket2 0.7.0" \
        "old-user 1.0.0 hyper-util,quinn,socket2 0.5.10" "quinn 0.11.0 socket2 0.6.6" \
        "socket2 0.5.10 libc" "socket2 0.6.6" "socket2 0.7.0" "tokio 1.0.0 socket2 0.6.6" > "$lk_tmp/head.lock"
ck "raised: repair succeeds"         "$(lk_repair "$lk_tmp/base.lock" "$lk_tmp/head.lock" mio old-user tokio)" "0"
ck "raised: to the lowest above"     "$(lk_deps hyper-util)" "socket2 0.6.6|"
ck "raised: cargo agrees"            "$(lk_cargo metadata --locked --format-version 1 >/dev/null 2>&1; echo $?)" "0"

# cargo relocked wide-user to socket2 0.5.10 and dropped 0.6.5. The lowest
# locked version above 0.6.5 is a pre-release that wide-user's range does not
# admit; 0.8.0 is above it and admitted.
lk_lock "app 0.1.0 beta-user,eight-user,five-user,wide-user" "beta-user 1.0.0 socket2 0.7.1-beta.1" \
        "eight-user 1.0.0 socket2 0.8.0" "five-user 1.0.0 socket2 0.5.10" "libc 0.2.0" "socket2 0.5.10 libc" \
        "socket2 0.6.5" "socket2 0.7.1-beta.1" "socket2 0.8.0" "wide-user 1.0.0 socket2 0.6.5" > "$lk_tmp/base.lock"
lk_lock "app 0.1.0 beta-user,eight-user,five-user,wide-user" "beta-user 1.0.0 socket2 0.7.1-beta.1" \
        "eight-user 1.0.0 socket2 0.8.0" "five-user 1.0.0 socket2 0.5.10" "libc 0.2.0" "socket2 0.5.10 libc" \
        "socket2 0.7.1-beta.1" "socket2 0.8.0" "wide-user 1.0.0 socket2 0.5.10" > "$lk_tmp/head.lock"
ck "pre-release: repair succeeds"    "$(lk_repair "$lk_tmp/base.lock" "$lk_tmp/head.lock" beta-user eight-user five-user wide-user)" "0"
ck "pre-release: skipped"            "$(lk_deps wide-user)" "socket2 0.8.0|"
ck "pre-release: cargo agrees"       "$(lk_cargo metadata --locked --format-version 1 >/dev/null 2>&1; echo $?)" "0"

# old-user 1.0.1 no longer uses socket2 0.5.10, but cargo relocked hyper-util
# and quinn to it. Moving both back leaves 0.5.10 unused, so cargo drops it and
# the libc only it used, and names the one socket2 left by name alone.
lk_lock "app 0.1.0 old-user,tokio" "hyper-util 0.1.20 socket2 0.6.5" "libc 0.2.0" "old-user 1.0.0 hyper-util,quinn,socket2 0.5.10" \
        "quinn 0.11.0 socket2 0.6.5" "socket2 0.5.10 libc" "socket2 0.6.5" "tokio 1.0.0 socket2 0.6.5" > "$lk_tmp/base.lock"
lk_lock "app 0.1.0 old-user,tokio" "hyper-util 0.1.20 socket2 0.5.10" "libc 0.2.0" "old-user 1.0.1 hyper-util,quinn" \
        "quinn 0.11.0 socket2 0.5.10" "socket2 0.5.10 libc" "socket2 0.6.5" "tokio 1.0.0 socket2 0.6.5" > "$lk_tmp/head.lock"
lk_lock "app 0.1.0 old-user,tokio" "hyper-util 0.1.20 socket2" "old-user 1.0.1 hyper-util,quinn" \
        "quinn 0.11.0 socket2" "socket2 0.6.5" "tokio 1.0.0 socket2" > "$lk_tmp/want.lock"
ck "unused: repair succeeds"         "$(lk_repair "$lk_tmp/base.lock" "$lk_tmp/head.lock" old-user tokio)" "0"
ck "unused: both moved back"         "$(lk_deps hyper-util)$(lk_deps quinn)" "socket2|socket2|"
ck "unused: as cargo writes it"      "$(diff "$lk_tmp/want.lock" "$lk_ws/Cargo.lock")" ""
cp "$lk_ws/Cargo.lock" "$lk_tmp/repaired.lock"
ck "unused: cargo leaves it as is"   "$(lk_cargo metadata --format-version 1 >/dev/null 2>&1; diff "$lk_tmp/repaired.lock" "$lk_ws/Cargo.lock")" ""
# A crate cargo cannot find offline fails every check, repaired or not.
mv "$lk_ws/vendor/socket2-0.5.10" "$lk_tmp/"
ck "offline failure: repair fails"   "$(lk_repair "$lk_tmp/base.lock" "$lk_tmp/head.lock" old-user tokio)" "1"
ck "offline failure: it says why"    "$(grep -c '^cargo metadata --locked --offline fails' "$lk_tmp/out")" "1"
ck "offline failure: lock untouched" "$(diff "$lk_tmp/head.lock" "$lk_ws/Cargo.lock")" ""
mv "$lk_tmp/socket2-0.5.10" "$lk_ws/vendor/"

rm -rf "$lk_tmp"

echo "== mirror-branches: fast-forward only =="
# Real repositories over file://, so what the mirror ends up holding is git's
# own answer. The steps' own shell runs, from the YAML.
mr_tmp="$(mktemp -d)"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$mr_tmp/gitconfig"
git config -f "$GIT_CONFIG_GLOBAL" user.name test
git config -f "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config -f "$GIT_CONFIG_GLOBAL" init.defaultBranch staging
python3 -c "
import yaml
d = yaml.safe_load(open('$REPO/.github/workflows/mirror-branches.yml'))
st = {x.get('name'): x for x in d['jobs']['mirror']['steps'] if x.get('name')}
open('$mr_tmp/check.sh', 'w').write(st['Find the branches the mirror lacks']['run'])
open('$mr_tmp/push.sh', 'w').write(st['Fast-forward the mirror']['run'])
"
mkdir -p "$mr_tmp/o"
git init -q "$mr_tmp/work"
mr_git() { git -C "$mr_tmp/work" "$@"; }
mr_commit() { mr_git commit -q --allow-empty -m "$1"; mr_git rev-parse HEAD; }
# A fresh source and mirror: both branches at one commit, pushed to both.
mr_reset() {
  rm -rf "$mr_tmp/o"/*.git "$mr_tmp/runner"
  git init -q --bare "$mr_tmp/o/r.git"; git init -q --bare "$mr_tmp/o/m.git"
  mr_git checkout -q --orphan "base-$RANDOM"; mr_base=$(mr_commit base)
  mr_git push -q "$mr_tmp/o/r.git" HEAD:refs/heads/staging HEAD:refs/heads/canary
  mr_git push -q "$mr_tmp/o/m.git" HEAD:refs/heads/staging HEAD:refs/heads/canary
}
mr_head() { git -C "$mr_tmp/o/$1.git" rev-parse -q --verify "refs/heads/$2" || echo none; }
# Runs both steps as the job would: the push only when the check found work.
# Prints the push step's exit code, or "-" when it was skipped.
mr_run() {
  mkdir -p "$mr_tmp/runner"; : > "$mr_tmp/out"
  local -a e=(GITHUB_SERVER_URL="file://$mr_tmp" MIRROR_URL="file://$mr_tmp/o/m.git" SOURCE_URL="file://$mr_tmp/o/r.git"
              BRANCHES="${1:-staging}" RUNNER_TEMP="$mr_tmp/runner" GITHUB_OUTPUT="$mr_tmp/out"
              GITHUB_STEP_SUMMARY="$mr_tmp/summary" GH_TOKEN=tok-SECRET-m SOURCE_TOKEN=tok-SECRET-s)
  env "${e[@]}" bash "$mr_tmp/check.sh" >/dev/null 2>&1 || { echo "check failed"; return; }
  local pending; pending=$(sed -n 's/^pending=//p' "$mr_tmp/out")
  if [ -z "$pending" ]; then echo -; return; fi
  env "${e[@]}" PENDING="$pending" bash "$mr_tmp/push.sh" >"$mr_tmp/push.log" 2>&1; echo "$?"
}

mr_reset
ck "up to date: nothing to push"     "$(mr_run)" "-"
mr_reset; mr_git checkout -q --detach "$mr_base"; new=$(mr_commit one); new=$(mr_commit two)
mr_git push -q "$mr_tmp/o/r.git" HEAD:refs/heads/staging
ck "behind: pushed"                  "$(mr_run)" "0"
ck "behind: now at the source"       "$(mr_head m staging)" "$new"
ck "behind: the summary says so"     "$(grep -c "staging: $mr_base -> $new" "$mr_tmp/summary")" "1"
mr_reset; git -C "$mr_tmp/o/m.git" update-ref -d refs/heads/canary
ck "missing in the mirror: created"  "$(mr_run canary)$(mr_head m canary)" "0$mr_base"
mr_reset; mr_git checkout -q --detach "$mr_base"; own=$(mr_commit private)
mr_git push -q "$mr_tmp/o/m.git" HEAD:refs/heads/staging
ck "mirror ahead: fails"             "$(mr_run)" "1"
ck "mirror ahead: left as it was"    "$(mr_head m staging)" "$own"
mr_reset; mr_git checkout -q --detach "$mr_base"; own=$(mr_commit private)
mr_git push -q "$mr_tmp/o/m.git" HEAD:refs/heads/staging
mr_git checkout -q --detach "$mr_base"; mr_commit public >/dev/null
mr_git push -q "$mr_tmp/o/r.git" HEAD:refs/heads/staging
ck "diverged: fails"                 "$(mr_run)" "1"
ck "diverged: not forced"            "$(mr_head m staging)" "$own"
# One branch diverged must not hold up another.
mr_git checkout -q --detach "$mr_base"; can=$(mr_commit canary)
mr_git push -q "$mr_tmp/o/r.git" HEAD:refs/heads/canary
ck "two, one diverged: fails"        "$(mr_run 'staging canary')" "1"
ck "two, one diverged: other pushed" "$(mr_head m canary)" "$can"
mr_reset; mr_git checkout -q --detach "$mr_base"; old=$(mr_commit one); mr_commit two >/dev/null
mr_git push -q "$mr_tmp/o/m.git" HEAD:refs/heads/staging
mr_git push -q -f "$mr_tmp/o/r.git" "$old:refs/heads/staging"
ck "source rewound: fails"           "$(mr_run)" "1"
ck "missing in the source: fails"    "$(mr_run nope)" "check failed"
# A new workflow file arrives enabled in the mirror, so the run says so.
mr_reset; mr_git checkout -q --detach "$mr_base"; mkdir -p "$mr_tmp/work/.github/workflows"
echo 'on: push' > "$mr_tmp/work/.github/workflows/new.yml"; mr_git add .github/workflows/new.yml
mr_git commit -q -m wf; mr_git push -q "$mr_tmp/o/r.git" HEAD:refs/heads/staging; : > "$mr_tmp/summary"
ck "new workflow: still pushed"      "$(mr_run)" "0"
ck "new workflow: named"             "$(grep -c 'New workflow, enabled in the mirror: `.github/workflows/new.yml`' "$mr_tmp/summary")" "1"
# The mirror refuses the push. The hook stands in for a ruleset, and for a
# run that got there first: with MR_LATER it moves the branch past this one.
mr_refuse() {
  local later=${1:-}
  cat > "$mr_tmp/o/m.git/hooks/pre-receive" <<HOOK
#!/bin/bash
# A ref update is refused inside the push's quarantine.
[ -z "$later" ] || env -u GIT_QUARANTINE_PATH git update-ref refs/heads/staging "$later"
echo refused >&2; exit 1
HOOK
  chmod +x "$mr_tmp/o/m.git/hooks/pre-receive"
}
mr_reset; mr_git checkout -q --detach "$mr_base"; new=$(mr_commit one)
mr_git push -q "$mr_tmp/o/r.git" HEAD:refs/heads/staging; mr_refuse
ck "refused: fails"                  "$(mr_run)" "1"
ck "refused: left as it was"         "$(mr_head m staging)" "$mr_base"
later=$(mr_commit two); rm "$mr_tmp/o/m.git/hooks/pre-receive"
mr_git push -q "$mr_tmp/o/m.git" HEAD:refs/hold/later; mr_refuse "$later"
ck "refused, another run past: ok"   "$(mr_run)" "0"
ck "the token never in the config"   "$(grep -c tok-SECRET "$mr_tmp/runner/mirror/.git/config")" "0"

unset GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL
rm -rf "$mr_tmp"

echo "== bump-pr: the pull request =="
bp_tmp="$(mktemp -d)"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$bp_tmp/gitconfig"
git config -f "$GIT_CONFIG_GLOBAL" user.name test
git config -f "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config -f "$GIT_CONFIG_GLOBAL" init.defaultBranch main
python3 -c "
import yaml
d = yaml.safe_load(open('$REPO/.github/actions/bump-pr/action.yml'))
open('$bp_tmp/step.sh', 'w').write(d['runs']['steps'][0]['run'])
"
# The source: a pin, then two merged pull requests, one whose merge commit has
# no body, a merge of an upstream that has merged two of its own, one of them
# stacked with no body, and a direct commit. An extra commit off the branch is a diverged pin.
bp_src="$bp_tmp/src"
git init -q "$bp_src"
bp_s() { git -C "$bp_src" "$@"; }
bp_s commit -q --allow-empty -m base; bp_pin=$(bp_s rev-parse HEAD)
bp_s checkout -q -b x; bp_s commit -q --allow-empty -m "x work"; bp_s checkout -q main
bp_s merge -q --no-ff -m "Merge pull request #7 from o/x" -m "Add @alice's thing" x
bp_s checkout -q -b y; bp_s commit -q --allow-empty -m "y work"; bp_s checkout -q main
bp_s merge -q --no-ff -m "Merge pull request #8 from o/y" y
bp_s checkout -q -b up "$bp_pin"
bp_s checkout -q -b u1; bp_s commit -q --allow-empty -m "u1 work"
bp_s checkout -q -b u0; bp_s commit -q --allow-empty -m "u0 work"; bp_s checkout -q u1
bp_s merge -q --no-ff -m "Merge pull request #2 from o/u0" u0; bp_s checkout -q up
bp_s merge -q --no-ff -m "Merge pull request #3 from o/u1" -m "Upstream @carol" u1
bp_s checkout -q -b sync main; bp_s merge -q --no-ff -m "Merge up into main" up
bp_s checkout -q -b z; bp_s commit -q --allow-empty -m "z work"; bp_s checkout -q sync
bp_s merge -q --no-ff -m "Merge pull request #10 from o/z" -m "Fix the sync" z; bp_s checkout -q main
bp_s merge -q --no-ff -m "Merge pull request #9 from o/sync" -m "Merge up" sync
bp_s commit -q --allow-empty -m "Fix by @bob"; bp_latest=$(bp_s rev-parse HEAD)
bp_s checkout -q --detach "$bp_pin"; bp_s commit -q --allow-empty -m off; bp_off=$(bp_s rev-parse HEAD); bp_s checkout -q main
# The caller's repository: main pins bp_pin in the file `pin`.
git init -q --bare "$bp_tmp/o.git"
git clone -q "$bp_tmp/o.git" "$bp_tmp/seed" 2>/dev/null
echo "$bp_pin" > "$bp_tmp/seed/pin"; git -C "$bp_tmp/seed" add pin
git -C "$bp_tmp/seed" commit -q -m seed; git -C "$bp_tmp/seed" push -q origin main
bp_move_base() { date +%N >> "$bp_tmp/seed/f"; git -C "$bp_tmp/seed" add f; git -C "$bp_tmp/seed" commit -q -m moved; git -C "$bp_tmp/seed" push -q origin main; }
# BP_PR is the open pull request; a fork's #99 is always listed. The branch's
# tip is the bot's, or one BP_HUMAN wrote or BP_COMMITTER rewrote, when set;
# BP_COMMENTS holds the pull request's one comment.
mkdir -p "$bp_tmp/bin"
cat > "$bp_tmp/bin/gh" <<'GHEOF'
#!/bin/bash
[ "${GH_TOKEN:-}" = tok-SECRET ] || { echo "gh without the app token: gh $*" >&2; exit 1; }
jq_arg() { local prev=; for a in "$@"; do [ "$prev" = --jq ] && { echo "$a"; return; }; prev=$a; done; }
case "$*" in
  "pr list --head ci/bump --base main "*)
    jq -n --arg n "${BP_PR:-}" '[{number: 99, isCrossRepository: true}] + [$n | select(. != "") | {number: tonumber, isCrossRepository: false}]' \
      | jq -r "$(jq_arg "$@")";;
  "api repos/o/r/commits/ci/bump "*)
    jq -n --arg t "$(git -C "$BP_TMP/o.git" rev-parse ci/bump^{tree})" --arg h "${BP_HUMAN:-}" --arg c "${BP_COMMITTER:-}" '{commit: {tree: {sha: $t}},
      author: {login: (if $h != "" then $h else "merge-bot[bot]" end)},
      committer: {login: (if $h != "" then "web-flow" elif $c != "" then $c else "merge-bot[bot]" end)}}' \
      | jq -r "$(jq_arg "$@")";;
  "api repos/o/r/issues/5/comments --paginate "*)
    jq -n --rawfile b "${BP_COMMENTS:-/dev/null}" '[{body: "looks good"}] + [$b | select(. != "") | {body: .}]' \
      | jq -r "$(jq_arg "$@")"
    seq 100000;;
  "api users/"*) echo 12345;;
  "api repos/o/u/pulls/2 --jq .title") echo "Stacked by @dave";;
  "api repos/o/s/pulls/"*) echo "Not Found" >&2; exit 1;;
  "pr create"*|"pr edit"*|"pr comment"*)
    echo "gh $1 $2" >> "$BP_TMP/log"
    prev=; for a in "$@"; do
      [ "$prev" = --body ] && printf '%s\n' "$a" > "$BP_TMP/body.$1-$2"
      [ "$prev" = --body-file ] && cp "$a" "$BP_TMP/body.$1-$2"
      prev=$a; done;;
  *) echo "unexpected: gh $*" >&2; exit 1;;
esac
GHEOF
chmod +x "$bp_tmp/bin/gh"
# A fresh checkout of main that pins $1, then the step, as on a runner.
bp_run() { # pin, env assignments -> the step's exit code
  local pin=$1; shift
  rm -rf "$bp_tmp/work" "$bp_tmp/runner" "$bp_tmp"/body.*; : > "$bp_tmp/log"; mkdir "$bp_tmp/runner"
  git clone -q "$bp_tmp/o.git" "$bp_tmp/work" 2>/dev/null
  echo "$pin" > "$bp_tmp/work/pin"
  ( cd "$bp_tmp/work" || exit 99
    env PATH="$bp_tmp/bin:$PATH" BP_TMP="$bp_tmp" GH_TOKEN=tok-SECRET APP_SLUG=merge-bot GITHUB_REPOSITORY=o/r \
      GITHUB_SERVER_URL=https://github.com RUNNER_TEMP="$bp_tmp/runner" SOURCE_REPO=o/s SOURCE_DIR="$bp_src" \
      SOURCE_BRANCH=main CURRENT="$bp_pin" LATEST="$pin" BASE_BRANCH=main PR_BRANCH=ci/bump TITLE="Bump s" \
      PATHS=$'pin\n' PREAMBLE= UPSTREAMS=$'\no/u up\n' "$@" bash "$bp_tmp/step.sh" ) > "$bp_tmp/out" 2>&1
  echo "$?"
}
bp_log() { tr '\n' '|' < "$bp_tmp/log"; }
bp_line() { grep -cxF -- "$1" "$bp_tmp/body.pr-create"; }
ck "new: opens, past a fork's"       "$(bp_run "$bp_latest")$(bp_log)" "0gh pr create|"
ck "new: the branch pins latest"     "$(git -C "$bp_tmp/o.git" show ci/bump:pin)" "$bp_latest"
ck "new: on main's tip"              "$(git -C "$bp_tmp/o.git" rev-parse ci/bump^)" "$(git -C "$bp_tmp/o.git" rev-parse main)"
ck "new: as the bot"                 "$(git -C "$bp_tmp/o.git" log -1 --format='%an %ae' ci/bump)" "merge-bot[bot] 12345+merge-bot[bot]@users.noreply.github.com"
ck "a merge with a title"            "$(bp_line "- [s#7](https://github.com/o/s/pull/7): Add @&#8203;alice's thing")" "1"
ck "a merge without one"             "$(bp_line "- [s#8](https://github.com/o/s/pull/8)")" "1"
ck "a direct commit"                 "$(bp_line "- \`${bp_latest:0:9}\` Fix by @&#8203;bob")" "1"
ck "only first-parent commits"       "$(grep -c '^- ' "$bp_tmp/body.pr-create")" "4"
ck "a merge's pull requests, linked to their repositories" "$(grep -A4 -xF -- '- [s#9](https://github.com/o/s/pull/9): Merge up' "$bp_tmp/body.pr-create" | tail -4 | tr '\n' '|')" \
   "  - [s#10](https://github.com/o/s/pull/10): Fix the sync|  - [u#3](https://github.com/o/u/pull/3): Upstream @&#8203;carol|  - [u#2](https://github.com/o/u/pull/2): Stacked by @&#8203;dave|- [s#8](https://github.com/o/s/pull/8)|"
ck "no warning on an upgrade"        "$(grep -c WARNING "$bp_tmp/body.pr-create")" "0"
ck "the same tree: nothing"          "$(bp_run "$bp_latest" BP_PR=5)$(bp_log)" "0"
bp_move_base
ck "a moved base: rebuilds"          "$(bp_run "$bp_latest" BP_PR=5)$(bp_log)" "0gh pr edit|"
ck "a moved base: on main's tip"     "$(git -C "$bp_tmp/o.git" rev-parse ci/bump^)" "$(git -C "$bp_tmp/o.git" rev-parse main)"
bp_move_base
ck "a human's commit: comments"      "$(bp_run "$bp_latest" BP_PR=5 BP_HUMAN=alice)$(bp_log)" "0gh pr comment|"
ck "and leaves the branch alone"     "$(git -C "$bp_tmp/o.git" rev-parse ci/bump^)" "$(git -C "$bp_tmp/o.git" rev-parse main^)"
cp "$bp_tmp/body.pr-comment" "$bp_tmp/comment"
ck "the same latest: no comment"     "$(bp_run "$bp_latest" BP_PR=5 BP_HUMAN=alice BP_COMMENTS="$bp_tmp/comment")$(bp_log)" "0"
ck "a rewritten commit: comments"    "$(bp_run "$bp_latest" BP_PR=5 BP_COMMITTER=alice)$(bp_log)" "0gh pr comment|"
git -C "$bp_tmp/o.git" update-ref -d refs/heads/ci/bump
ck "diverged: opens"                 "$(bp_run "$bp_latest" CURRENT="$bp_off" PREAMBLE=$'\n> note\n')$(bp_log)" "0gh pr create|"
ck "diverged: warns"                 "$(bp_line "> The current pin \`${bp_off:0:9}\` has 1 commit(s) that are not on \`main\`. Merging this drops them.")" "1"
ck "the preamble comes first"        "$(head -3 "$bp_tmp/body.pr-create" | cut -c1-6 | tr '\n' '|')" "> note||Bumps |"
ck "an unchanged pin: nothing"       "$(bp_run "$bp_pin")$(bp_log)" "0"
ck "checkout's token: refused"       "$(bp_run "$bp_latest" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader GIT_CONFIG_VALUE_0=x)$(bp_log)" "1"
ck "an upstream's own merge"         "$(bp_run "$(bp_s rev-parse up)")$(grep -c '^- \[u#3\]' "$bp_tmp/body.pr-create")" "01"
ck "no upstreams: the source's"      "$(bp_run "$bp_latest" UPSTREAMS=)$(grep -c '^  - \[s#' "$bp_tmp/body.pr-create")" "03"
ck "not the pin's own"               "$(bp_run "$bp_latest" CURRENT="$(bp_s rev-parse up)")$(grep '^  - ' "$bp_tmp/body.pr-create" | cut -c1-10)" "0  - [s#10]"
ck "an unknown upstream rev fails"   "$(bp_run "$bp_latest" UPSTREAMS='o/u nope')$(bp_log)" "1"

unset GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL
rm -rf "$bp_tmp"

echo "== notify-ci-state: Slack hears a change, not a pass =="
ns_tmp="$(mktemp -d)"; mkdir -p "$ns_tmp/bin" "$ns_tmp/art" "$ns_tmp/runs"
python3 -c "
import yaml
d = yaml.safe_load(open('$REPO/.github/actions/notify-ci-state/action.yml'))
st = {x['name']: x for x in d['runs']['steps']}
open('$ns_tmp/decide.sh', 'w').write(st['Compare with the last checked run']['run'])
open('$ns_tmp/post.sh', 'w').write(st['Post to Slack']['run'])
"
# An artifact name is a file in art/, one JSON object per upload, oldest first;
# the API lists newest first, 100 to a page. runs/<id> is a run's event and
# path. NS_GH_FAIL fails the listing of names that contain it, NS_RUN_FAIL
# the run lookup, NS_JOBS_FAIL the jobs; jobs.json is the run's jobs.
cat > "$ns_tmp/bin/gh" <<'GHEOF'
#!/bin/bash
[ "${GH_TOKEN:-}" = gh-tok ] || { echo "gh without github.token: gh $*" >&2; exit 1; }
jq_arg() { local prev=; for a in "$@"; do [ "$prev" = --jq ] && { echo "$a"; return; }; prev=$a; done; }
case "$*" in
  "api repos/o/r/actions/artifacts?name="*"&per_page=100&page="*)
    q=${2#*name=}; n=${q%%&*}; page=${q##*page=}
    [ -z "${NS_GH_FAIL:-}" ] || [[ $n != *"$NS_GH_FAIL"* ]] || { echo "HTTP 403" >&2; exit 1; }
    echo "$n $page" >> "$NS_TMP/listed"
    { tac "$NS_TMP/art/$n" 2>/dev/null || true; } | tail -n +$(( (page - 1) * 100 + 1 )) | head -100 | jq -s '{artifacts: .}';;
  "api repos/o/r/actions/runs/"*" --jq "*)
    [ -z "${NS_RUN_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
    id=${2##*/}; jq -r "$(jq_arg "$@")" "$NS_TMP/runs/$id";;
  "api --paginate repos/o/r/actions/runs/"*"/jobs?filter=latest&per_page=100 "*)
    [ -z "${NS_JOBS_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
    jq -r "$(jq_arg "$@")" "$NS_TMP/jobs.json";;
  *) echo "unexpected: gh $*" >&2; exit 1;;
esac
GHEOF
# Slack: the headers come from stdin and the payload from a file. NS_SLACK is
# the answer, NS_CURL_RC curl's exit code.
cat > "$ns_tmp/bin/curl" <<'CURLEOF'
#!/bin/bash
echo "$*" >> "$NS_TMP/curl.argv"
cat >> "$NS_TMP/curl.headers"
prev=; for a in "$@"; do [ "$prev" = --data-binary ] && jq -r .channel,.text "${a#@}" >> "$NS_TMP/posts"; prev=$a; done
[ "${NS_CURL_RC:-0}" = 0 ] || { echo "curl: (6) Could not resolve host" >&2; exit "$NS_CURL_RC"; }
echo "${NS_SLACK:-{\"ok\":true\}}"
CURLEOF
chmod +x "$ns_tmp/bin/gh" "$ns_tmp/bin/curl"
# The run's jobs: one passed, this one still running, and $@ failed.
ns_jobs() { printf '%s\n' "$@" | sed '/^$/d' | jq -R '{name: ., conclusion: "failure"}' \
  | jq -s '{jobs: ([{name: "build", conclusion: "success"}, {name: "notify", conclusion: null}] + .)}' > "$ns_tmp/jobs.json"; }
ns_jobs
# An upload: name, run id [branch repo-id head-repo-id [event path]]. The run's
# event and path are written when given.
ns_upload() {
  echo >> "$ns_tmp/clock"; local n; n=$(wc -l < "$ns_tmp/clock")
  jq -nc --arg t "$(printf '2026-11-21T%02d:%02d:00Z' $((n / 60)) $((n % 60)))" --argjson id "$2" --arg b "${3:-staging}" \
     --argjson r "${4:-7}" --argjson h "${5:-${4:-7}}" \
     '{created_at: $t, expired: false, workflow_run: {id: $id, head_branch: $b, repository_id: $r, head_repository_id: $h}}' >> "$ns_tmp/art/$1"
  [ -z "${6:-}" ] || printf '%s\t%s\n' "$6" "$7" | jq -R 'split("\t") | {event: .[0], path: .[1]}' > "$ns_tmp/runs/$2"
}
# One run of the action, as run id 100 + the runs so far unless GITHUB_RUN_ID
# is given: decide; upload, as the record step would when it is asked to;
# post, when there is text. -> "<the artifact recorded>|<the post>"
ns_run() { # result checked [env assignments]
  local result=$1 checked=$2; shift 2
  rm -rf "$ns_tmp/runner"; mkdir "$ns_tmp/runner"; : > "$ns_tmp/output"; : > "$ns_tmp/posts"; : > "$ns_tmp/listed"
  echo >> "$ns_tmp/runs.n"
  local id=$((100 + $(wc -l < "$ns_tmp/runs.n"))) a
  for a in "$@"; do [[ $a == GITHUB_RUN_ID=* ]] && id=${a#*=}; done
  env PATH="$ns_tmp/bin:$PATH" NS_TMP="$ns_tmp" GH_TOKEN=gh-tok RESULT="$result" CHECKED="$checked" \
    GITHUB_REPOSITORY=o/r GITHUB_REPOSITORY_ID=7 GITHUB_REF_NAME=staging GITHUB_EVENT_NAME=schedule \
    GITHUB_WORKFLOW_REF=o/r/.github/workflows/ci.yml@refs/heads/staging GITHUB_WORKFLOW=CI \
    GITHUB_SERVER_URL=https://github.com GITHUB_RUN_ID="$id" GITHUB_SHA=0123456789abcdef \
    RUNNER_TEMP="$ns_tmp/runner" GITHUB_OUTPUT="$ns_tmp/output" "$@" bash "$ns_tmp/decide.sh" > "$ns_tmp/out" 2>&1
  local rc=$? art text
  art=$(sed -n 's/^artifact=//p' "$ns_tmp/output"); text=$(sed -n 's/^text=//p' "$ns_tmp/output")
  if [ -n "$art" ]; then
    [ "$(cat "$(sed -n 's/^path=//p' "$ns_tmp/output")")" = "${art##*-}" ] || art="$art(the file disagrees)"
    # What the runner would have set, from the same assignments.
    local b=staging ev=schedule w=o/r/.github/workflows/ci.yml@x
    for a in "$@"; do case $a in GITHUB_REF_NAME=*) b=${a#*=};; GITHUB_EVENT_NAME=*) ev=${a#*=};; GITHUB_WORKFLOW_REF=*) w=${a#*=};; esac; done
    w=${w%%@*}
    ns_upload "$art" "$id" "$b" 7 7 "$ev" "${w#o/r/}"
  fi
  if [ -n "$text" ]; then
    env PATH="$ns_tmp/bin:$PATH" NS_TMP="$ns_tmp" SLACK_TOKEN=xoxb-SECRET CHANNEL='#ci' TEXT="$text" \
      RUNNER_TEMP="$ns_tmp/runner" "$@" bash "$ns_tmp/post.sh" >> "$ns_tmp/out" 2>&1 || rc="post exited $?"
  fi
  [ "$rc" = 0 ] || art="rc=$rc $art"
  echo "$art|$(sed -E 's#https://github.com/o/r/actions/runs/[0-9]+#<run>#' "$ns_tmp/posts" | tr '\n' ' ')"
}
ns_red="#ci :red_circle: o/r \`CI\` on staging is red at 012345678: test (a), lint <run> "
ns_green="#ci :large_green_circle: o/r \`CI\` on staging is green again at 012345678 <run> "
ck "first run green: records, no post"  "$(ns_run success true)" "ci-state-ci.yml-staging-success|"
ns_jobs "test (a)" lint
ck "green -> red: posts the failed jobs" "$(ns_run failure true)" "ci-state-ci.yml-staging-failure|$ns_red"
ck "red -> red: silent"                 "$(ns_run failure true)" "ci-state-ci.yml-staging-failure|"
# A skipped or cancelled run says nothing about the branch.
ck "cancelled: records nothing"         "$(ns_run cancelled true)" "|"
ck "unchecked green: records nothing"   "$(ns_run success false)" "|"
ck "no checked at all: records nothing" "$(ns_run success '')" "|"
ck "red -> green: posts green"          "$(ns_run success true)" "ci-state-ci.yml-staging-success|$ns_green"
ck "green -> green: silent"             "$(ns_run success true)" "ci-state-ci.yml-staging-success|"
ck "unchecked red: records nothing"     "$(ns_run failure false)" "|"
ck "and the next green is not news"     "$(ns_run success true)" "ci-state-ci.yml-staging-success|"
ck "the token is never printed"         "$(grep -c SECRET "$ns_tmp/out")" "0"
ck "nor on curl's command line"         "$(grep -c SECRET "$ns_tmp/curl.argv")" "0"
ck "it is a header, on stdin"           "$(grep -cxF 'Authorization: Bearer xoxb-SECRET' "$ns_tmp/curl.headers")" "2"
# A refusal is a warning, and the state is still recorded: the next red run
# does not post the same red again.
ck "Slack refuses: records and posted"  "$(ns_run failure true NS_SLACK='{"ok":false,"error":"not_in_channel"}')" \
   "ci-state-ci.yml-staging-failure|$ns_red"
ck "and warns with Slack's reason"      "$(grep -c '^::warning::Slack did not take the message (not_in_channel)' "$ns_tmp/out")" "1"
ck "and the next red is silent"         "$(ns_run failure true)" "ci-state-ci.yml-staging-failure|"
ck "Slack unreachable: warns, exit 0"   "$(ns_run success true NS_CURL_RC=6)$(grep -c '^::warning::Slack did not' "$ns_tmp/out")" \
   "ci-state-ci.yml-staging-success|${ns_green}1"
ck "an HTML error page: warns"          "$(ns_run failure true NS_SLACK='<html>502</html>')$(grep -c '^::warning::Slack did not' "$ns_tmp/out")" \
   "ci-state-ci.yml-staging-failure|${ns_red}1"
# Staging is red. None of these is a state of staging's scheduled ci.yml, so
# each would make a green look like no change if it counted.
ns_upload ci-state-ci.yml-staging-success 900 2>/dev/null; rm -f "$ns_tmp/runs/900"
sed -i '$ s/"expired":false/"expired":true/' "$ns_tmp/art/ci-state-ci.yml-staging-success"
ns_upload ci-state-ci.yml-staging-success 901 staging 7 8 schedule .github/workflows/ci.yml   # a fork's
ns_upload ci-state-ci.yml-staging-success 903 staging-x 7 7 schedule .github/workflows/ci.yml # another branch's
ns_upload ci-state-ci.yml-staging-success 904 staging 7 7 pull_request .github/workflows/ci.yml
ns_upload ci-state-ci.yml-staging-success 905 staging 7 7 schedule .github/workflows/other.yml
ck "only staging's own scheduled ci.yml counts" "$(ns_run success true GITHUB_RUN_ID=1000)" "ci-state-ci.yml-staging-success|$ns_green"
# A re-run of an old run uploads last, and its state is the old commit's.
ck "a re-run of an old run says nothing" "$(ns_run failure true GITHUB_RUN_ID=150)" "|"
ck "and does not count as the newest"   "$(ns_run success true GITHUB_RUN_ID=1001)" "ci-state-ci.yml-staging-success|"
# Two runs that finished out of order, each before the other recorded: the
# newer run's state is the one that holds.
ns_upload ci-state-ci.yml-b6-success 5000 b6 7 7 schedule .github/workflows/ci.yml
ns_upload ci-state-ci.yml-b6-failure 4999 b6 7 7 schedule .github/workflows/ci.yml
ck "the newest run, not the newest upload" "$(ns_run success true GITHUB_REF_NAME=b6 GITHUB_RUN_ID=5001)" "ci-state-ci.yml-b6-success|"
# An earlier attempt of this run does: it posted red, so the green is news.
ck "an earlier attempt of this run counts" "$(ns_run failure true GITHUB_RUN_ID=1002 >/dev/null; ns_run success true GITHUB_RUN_ID=1002)" \
   "ci-state-ci.yml-staging-success|$ns_green"
ns_jobs j1 j2 j3 j4 j5 j6 j7
ck "a long list is cut, a / is a -"     "$(ns_run failure true GITHUB_REF_NAME=feat/x)" \
   "ci-state-ci.yml-feat-x-failure|#ci :red_circle: o/r \`CI\` on feat/x is red at 012345678: j1, j2, j3, j4, j5 and 2 more <run> "
# feat-x shares feat/x's artifact name, not its state.
ck "a branch with the same name is not the same" "$(ns_run failure true GITHUB_REF_NAME=feat-x)" \
   "ci-state-ci.yml-feat-x-failure|#ci :red_circle: o/r \`CI\` on feat-x is red at 012345678: j1, j2, j3, j4, j5 and 2 more <run> "
ns_jobs "test (ubuntu-latest, stable)" "a&b<c>"
ck "a comma in a job name is kept, markup escaped" "$(ns_run failure true GITHUB_REF_NAME='x<y>')" \
   "ci-state-ci.yml-x-y--failure|#ci :red_circle: o/r \`CI\` on x&lt;y&gt; is red at 012345678: test (ubuntu-latest, stable), a&amp;b&lt;c&gt; <run> "
ns_jobs
ck "no failed job found: the run alone" "$(ns_run failure true GITHUB_REF_NAME=b2)" \
   "ci-state-ci.yml-b2-failure|#ci :red_circle: o/r \`CI\` on b2 is red at 012345678: see the run <run> "
ck "jobs not listed: the run, and warns" "$(ns_run failure true GITHUB_REF_NAME=b2a NS_JOBS_FAIL=1)$(grep -c "^::warning::Could not list the run's jobs" "$ns_tmp/out")" \
   "ci-state-ci.yml-b2a-failure|#ci :red_circle: o/r \`CI\` on b2a is red at 012345678: see the run <run> 1"
# A listing that fails warns: it is not the same as having no state. Either
# listing: the first one's failure is not hidden by the second's success.
ns_run failure true GITHUB_REF_NAME=b3 >/dev/null
for f in success failure; do
  ck "no $f listing: green says nothing" "$(ns_run success true GITHUB_REF_NAME=b3 NS_GH_FAIL=b3-$f)$(grep -c '^::warning::Could not read' "$ns_tmp/out")" \
     "ci-state-ci.yml-b3-success|1"
done
ck "no run lookup: red posts"           "$(ns_run failure true GITHUB_REF_NAME=b3 NS_RUN_FAIL=1)$(grep -c '^::warning::Could not read' "$ns_tmp/out")" \
   "ci-state-ci.yml-b3-failure|#ci :red_circle: o/r \`CI\` on b3 is red at 012345678: see the run <run> 1"
ck "first run red: posts"               "$(ns_run failure true GITHUB_REF_NAME=b4)" \
   "ci-state-ci.yml-b4-failure|#ci :red_circle: o/r \`CI\` on b4 is red at 012345678: see the run <run> "
ck "another workflow has its own state" "$(ns_run success true GITHUB_REF_NAME=b4 GITHUB_WORKFLOW_REF=o/r/.github/workflows/nightly.yml@refs/heads/b4)" \
   "ci-state-nightly.yml-b4-success|"
# Two workflows on one branch, each red in turn: each message names its own,
# and the green one's recovery says nothing of the other.
ns_ci=(GITHUB_REF_NAME=b7 GITHUB_WORKFLOW_REF=o/r/.github/workflows/ci.yml@refs/heads/b7 GITHUB_WORKFLOW=CI)
ns_ba=(GITHUB_REF_NAME=b7 GITHUB_WORKFLOW_REF=o/r/.github/workflows/bump-advisories.yml@refs/heads/b7 GITHUB_WORKFLOW='Bump `crates` & advisories')
ck "two workflows: CI's red names CI"   "$(ns_run failure true "${ns_ci[@]}")" \
   "ci-state-ci.yml-b7-failure|#ci :red_circle: o/r \`CI\` on b7 is red at 012345678: see the run <run> "
ck "the other's red names it, escaped"  "$(ns_run failure true "${ns_ba[@]}")" \
   "ci-state-bump-advisories.yml-b7-failure|#ci :red_circle: o/r \`Bump 'crates' &amp; advisories\` on b7 is red at 012345678: see the run <run> "
ck "its green names it alone"           "$(ns_run success true "${ns_ba[@]}")" \
   "ci-state-bump-advisories.yml-b7-success|#ci :large_green_circle: o/r \`Bump 'crates' &amp; advisories\` on b7 is green again at 012345678 <run> "
ck "and CI is still red"                "$(ns_run failure true "${ns_ci[@]}")" "ci-state-ci.yml-b7-failure|"
# Ninety days of runs: the newest page is enough, and a page with none of
# this branch's leads to the next.
for i in $(seq 1 150); do ns_upload ci-state-ci.yml-b5-success "$i" b5 7 7 schedule .github/workflows/ci.yml; done
ck "one page when it has the state"     "$(ns_run failure true GITHUB_REF_NAME=b5 GITHUB_RUN_ID=2000)$(tr '\n' ' ' < "$ns_tmp/listed")" \
   "ci-state-ci.yml-b5-failure|#ci :red_circle: o/r \`CI\` on b5 is red at 012345678: see the run <run> ci-state-ci.yml-b5-success 1 ci-state-ci.yml-b5-failure 1 "
for i in $(seq 1 100); do ns_upload ci-state-ci.yml-b5-success "$((3000 + i))" b5-other 7 7 schedule .github/workflows/ci.yml; done
ck "the next page when it has not"      "$(ns_run success true GITHUB_REF_NAME=b5 GITHUB_RUN_ID=4000)$(tr '\n' ' ' < "$ns_tmp/listed")" \
   "ci-state-ci.yml-b5-success|#ci :large_green_circle: o/r \`CI\` on b5 is green again at 012345678 <run> ci-state-ci.yml-b5-success 1 ci-state-ci.yml-b5-success 2 ci-state-ci.yml-b5-failure 1 "
# The record step, which ns_run stands in for. It comes before the post, so a
# failed upload fails the job before Slack hears anything; overwrite lets a
# re-run of the job upload the name again.
ck "the record step"                    "$(python3 -c "
import yaml
d = yaml.safe_load(open('$REPO/.github/actions/notify-ci-state/action.yml'))
s = d['runs']['steps']
r = [i for i, x in enumerate(s) if x.get('uses', '').startswith('actions/upload-artifact@')]
p = [i for i, x in enumerate(s) if x.get('name') == 'Post to Slack']
w = s[r[0]]['with']
print(r, p, s[r[0]]['if'], w['name'], w['path'], w['retention-days'], w['overwrite'], s[p[0]]['if'], sorted(d['inputs']))
")" "[1] [2] steps.decide.outputs.artifact != '' \${{ steps.decide.outputs.artifact }} \${{ steps.decide.outputs.path }} 90 True steps.decide.outputs.text != '' ['channel', 'checked', 'result', 'slack-token']"
rm -rf "$ns_tmp"

echo
echo "  ${pass} passed, ${fail} failed"
exit $(( fail > 0 ))
