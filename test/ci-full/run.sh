#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs the full step of ci-full.yml, taken from the workflow itself, in
# scratch projects: a project without a ci-full command and one whose ci-local
# fails must fail the step, and a green one must run every dependency. The
# step and its job must also carry nothing that skips them or hides a failure,
# and the clojure-deps step must get the caller's commands, after breto and
# before the full step.
#
# Needs yq (mikefarah) and breto.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
workflow="${root}/.github/workflows/ci-full.yml"
job='.jobs.ci-full'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cases=0
failures=0

# same NAME GOT WANT
same() {
  cases=$((cases + 1))
  if [ "$2" != "$3" ]; then
    failures=$((failures + 1))
    echo "::error::$1: got '$2', want '$3'"
  fi
}

yq "${job}.steps[] | select(.id == \"full\") | .run" "$workflow" > "${work}/full"
if [ ! -s "${work}/full" ]; then
  echo "::error::ci-full.yml's ci-full job has no step with the id full"
  exit 1
fi

# start NAME COMMANDS runs the step in a project with these breto commands, in
# the background; ci-heavy leaves the file ran behind.
start() {
  local dir="${work}/$1"
  mkdir -p "$dir"
  printf '{:commands {%s}}\n' "$2" > "${dir}/.breto.edn"
  (
    breto allow --dir "$dir"
    cd "$dir"
    status=0
    bash -e "${work}/full" || status=$?
    echo "$status" > "${dir}/status"
  ) > "${dir}/log" 2>&1 &
}

# finished NAME WANT_STATUS WANT_RAN checks a project once every run ended.
finished() {
  local dir="${work}/$1" ran=no
  [ ! -e "${dir}/ran" ] || ran=yes
  same "$1: exit code" "$(cat "${dir}/status" 2> /dev/null || echo none)" "$2"
  same "$1: ci-heavy ran" "$ran" "$3"
}

heavy='"ci-heavy" {:run ["touch" "ran"]} "ci-full" {:depends ["ci-local" "ci-heavy"]}'
start undefined '"ci-local" {:run ["true"]}'
start failing "\"ci-local\" {:run [\"sh\" \"-c\" \"exit 3\"]} ${heavy}"
start green "\"ci-local\" {:run [\"true\"]} ${heavy}"
wait
finished undefined 1 no
finished failing 3 no
finished green 0 yes

same "conditions on the job and the full step" \
  "$(yq "[${job}, (${job}.steps[] | select(.id == \"full\"))] | map(select(has(\"if\") or has(\"continue-on-error\"))) | length" "$workflow")" 0
same "order of the steps" \
  "$(yq "${job}.steps[] | (.uses // .id) | sub(\"@.*\$\", \"\")" "$workflow" | tr '\n' ' ')" \
  "actions/checkout metio/ci/breto metio/ci/clojure-deps full "
deps="${job}.steps[] | select(.uses // \"\" | test(\"/clojure-deps@\"))"
same "condition of the clojure-deps step" "$(yq "${deps} | .if" "$workflow")" "inputs.clojure-prepare != ''"
# shellcheck disable=SC2016 # a GitHub expression, not a shell one
same "commands of the clojure-deps step" "$(yq "${deps} | .with.prepare" "$workflow")" '${{ inputs.clojure-prepare }}'

echo "${cases} cases, ${failures} failures"
[ "$failures" -eq 0 ]
