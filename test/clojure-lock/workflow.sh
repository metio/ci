#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Checks the lock job of clojure.yml: it restores no cache, runs the checker of
# the commit the workflow itself runs at, and refuses to run one from anywhere
# else. The step that decides both is taken from the workflow and run.
#
# Needs yq (mikefarah).
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
workflow="${root}/.github/workflows/clojure.yml"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cases=0
failures=0
# is NAME WANT EXPRESSION compares what yq prints for an expression.
is() {
  local got
  cases=$((cases + 1))
  got=$(yq "$3" "$workflow")
  [ "$got" = "$2" ] || { echo "::error::$1: '${got}', want '$2'"; failures=$((failures + 1)); }
}

is "cache-mode" none '.jobs.lock.cache-mode'
is "if" '${{ !inputs.warm-only }}' '.jobs.lock.if'
is "actions/cache steps" 0 '[.jobs.lock.steps[] | select(.uses // "" | test("^actions/cache"))] | length'
is "breto steps with a cache" 0 '[.jobs.lock.steps[] | select(.uses // "" | test("^metio/ci/breto@")) | select(.with.cache != "false")] | length'
is "breto steps" 1 '[.jobs.lock.steps[] | select(.uses // "" | test("^metio/ci/breto@"))] | length'
is "checkouts of the checker" 1 '[.jobs.lock.steps[] | select(.with.path == ".metio-ci")] | length'
is "repository of the checker" '${{ job.workflow_repository }}' '.jobs.lock.steps[] | select(.with.path == ".metio-ci") | .with.repository'
is "ref of the checker" '${{ job.workflow_sha }}' '.jobs.lock.steps[] | select(.with.path == ".metio-ci") | .with.ref'
is "sha the guard reads" '${{ job.workflow_sha }}' '.jobs.lock.steps[] | select(.id == "lock") | .env.SHA'
is "steps after the guard that ignore it" 0 '[.jobs.lock.steps[2:][] | select(.if != "steps.lock.outputs.present == '"'true'"'")] | length'
is "position of the guard" lock '.jobs.lock.steps[1].id'

yq '.jobs.lock.steps[] | select(.id == "lock") | .run' "$workflow" > "${work}/guard"
touch "${work}/deps-lock.edn"
# guard NAME LOCK SHA STATUS OUTPUT runs the guard and checks what it decides.
guard() {
  local status=0
  cases=$((cases + 1))
  : > "${work}/output"
  (cd "$work" && LOCK=$2 SHA=$3 GITHUB_OUTPUT="${work}/output" bash guard) > "${work}/log" 2>&1 || status=$?
  if [ "$status" != "$4" ] || [ "$(cat "${work}/output")" != "$5" ]; then
    echo "::error::$1: status ${status}, output '$(cat "${work}/output")', want $4 and '$5'"
    failures=$((failures + 1))
  fi
}
sha=07236db4ab0856cd25373ba97f526103b3a777ba
guard "a lock and a full sha" deps-lock.edn "$sha" 0 present=true
guard "no lock" none.edn "$sha" 0 present=false
guard "a lock and no sha" deps-lock.edn "" 1 ""
guard "a lock and a branch" deps-lock.edn main 1 ""

echo "clojure-lock workflow: ${cases} cases, ${failures} failed"
[ "$failures" -eq 0 ]
