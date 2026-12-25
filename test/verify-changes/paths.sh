#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs the paths step of verify.yml's changes job, taken from the workflow
# itself, with the BASE and HEAD its env resolves from event payloads, in a
# scratch repository. A pull request diffs its own range, a merge group diffs
# its entry's own delta, an event without SHAs fails the step instead of
# skipping every probe, and the dco dogfood job runs only on pull requests,
# since the queue's merge commit carries no sign-off.
#
# Needs yq (mikefarah) and git.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
workflow="${root}/.github/workflows/verify.yml"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

yq '.jobs.changes.steps[] | select(.id == "paths") | .run' "$workflow" > "${work}/paths"
if [ ! -s "${work}/paths" ] || [ "$(head -n 1 "${work}/paths")" = null ]; then
  echo "::error::verify.yml's changes job has no step with the id paths"
  exit 1
fi
base_expr=$(yq '.jobs.changes.steps[] | select(.id == "paths") | .env.BASE' "$workflow")
head_expr=$(yq '.jobs.changes.steps[] | select(.id == "paths") | .env.HEAD' "$workflow")

cases=0
failures=0
fail() {
  echo "::error::$*"
  failures=$((failures + 1))
}

# resolve EXPR EVENT prints the value an env expression of the form
# ${{ a || b ... }} over github.event.* takes for the payload in file EVENT:
# the first non-empty operand, as GitHub's || gives it.
resolve() {
  local expr=$1 event=$2 inner operand value
  case $expr in
    ('${{ '*' }}') ;;
    (*) echo "::error::unsupported env expression: ${expr}" >&2; return 1 ;;
  esac
  inner=${expr#'${{ '}
  inner=${inner%' }}'}
  while [ -n "$inner" ]; do
    operand=${inner%%" || "*}
    if [ "$operand" = "$inner" ]; then inner=; else inner=${inner#*" || "}; fi
    case $operand in
      (github.event.*) ;;
      (*) echo "::error::unsupported operand: ${operand}" >&2; return 1 ;;
    esac
    value=$(yq -p json -oy ".${operand#github.event.} // \"\"" "$event")
    if [ -n "$value" ]; then
      printf '%s' "$value"
      return 0
    fi
  done
  return 0
}

repo="${work}/repo"
git init -q -b main "$repo"
g() { git -C "$repo" -c user.name=ci -c user.email=ci@example.invalid -c commit.gpgsign=false "$@"; }
echo readme > "${repo}/README.md"
g add README.md
g commit -q -m base
base=$(g rev-parse HEAD)
g switch -q -c topic
mkdir -p "${repo}/breto"
echo action > "${repo}/breto/action.yml"
g add breto/action.yml
g commit -q -m topic
topic=$(g rev-parse HEAD)
g switch -q main
g merge -q --no-ff -m queue topic
queue=$(g rev-parse HEAD)

# expect NAME EVENT_NAME EVENT_JSON WANT runs the step for the payload and
# checks its breto output against WANT, or that it fails when WANT is fail.
expect() {
  local name=$1 event_name=$2 want=$4 b h status=0 got
  cases=$((cases + 1))
  printf '%s' "$3" > "${work}/event.json"
  if ! b=$(resolve "$base_expr" "${work}/event.json") || ! h=$(resolve "$head_expr" "${work}/event.json"); then
    fail "${name}: cannot resolve the env of the paths step"
    return 0
  fi
  : > "${work}/output"
  (
    cd "$repo"
    BASE=$b HEAD=$h GITHUB_EVENT_NAME=$event_name GITHUB_OUTPUT="${work}/output" \
      bash "${work}/paths"
  ) > "${work}/log" 2>&1 || status=$?
  got=$(sed -n 's/^breto=//p' "${work}/output")
  if [ "$want" = fail ]; then
    [ "$status" -ne 0 ] || fail "${name}: exited 0, want a failure"
  elif [ "$status" -ne 0 ] || [ "$got" != "$want" ]; then
    fail "${name}: breto=${got} (status ${status}), want ${want}"
    cat "${work}/log"
  fi
}

expect "pull request" pull_request \
  "{\"pull_request\":{\"base\":{\"sha\":\"${base}\"},\"head\":{\"sha\":\"${topic}\"}}}" true
expect "merge group" merge_group \
  "{\"merge_group\":{\"base_sha\":\"${base}\",\"head_sha\":\"${queue}\"}}" true
expect "merge group behind an entry that touched breto" merge_group \
  "{\"merge_group\":{\"base_sha\":\"${queue}\",\"head_sha\":\"${queue}\"}}" false
expect "push" push '{}' fail

cases=$((cases + 1))
dco_if=$(yq '.jobs.dco.if' "$workflow")
case $dco_if in
  (*"github.event_name == 'pull_request'"*) ;;
  (*) fail "dco runs outside pull_request: ${dco_if}" ;;
esac

echo "${cases} cases, ${failures} failed"
[ "$failures" -eq 0 ]
