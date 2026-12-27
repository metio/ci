#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs the check step of dco, taken from its action.yml, in scratch
# repositories and checks whether it passes. A range the step cannot walk in
# full (no base or head, an end the clone lacks, a shallow clone) must fail it,
# since a pass there would vouch for commits nobody checked.
#
# Needs yq (mikefarah) and git.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

yq '.runs.steps[] | select(.id == "check") | .run' \
  "${root}/dco/action.yml" > "${work}/check"
if [ ! -s "${work}/check" ] || [ "$(head -n 1 "${work}/check")" = null ]; then
  echo "::error::dco/action.yml has no step with the id check"
  exit 1
fi

failures=0
cases=0
trailer='Signed-off-by: test <test@example.invalid>'

# g DIR ARG... runs git in DIR with an identity and without signing.
g() {
  local dir=$1
  shift
  git -C "$dir" -c user.name=test -c user.email=test@example.invalid \
    -c commit.gpgsign=false "$@"
}

# commit DIR MESSAGE [GIT-ARG...] adds an empty commit and prints its SHA. The
# message goes through a file, since a long one overflows the argument list.
commit() {
  local dir=$1
  printf '%s\n' "$2" > "${work}/message"
  shift 2
  g "$dir" commit -q --allow-empty -F "${work}/message" "$@"
  git -C "$dir" rev-parse HEAD
}

# expect NAME DIR BASE HEAD WANT runs the step in DIR the way GitHub runs a
# bash step and checks that it ends as WANT, pass or fail.
expect() {
  local name=$1 dir=$2 base=$3 head=$4 want=$5 got=pass
  cases=$((cases + 1))
  (cd "$dir" && BASE=$base HEAD=$head \
    bash --noprofile --norc -eo pipefail "${work}/check") > "${work}/log" 2>&1 || got=fail
  if [ "$got" != "$want" ]; then
    echo "::error::${name}: the step ended as ${got}, want ${want}"
    cat "${work}/log"
    failures=$((failures + 1))
  fi
}

origin="${work}/origin"
git init -q -b main "$origin"
base=$(commit "$origin" "base")
g "$origin" switch -q -c signed
signed=$(commit "$origin" "signed

${trailer}")
g "$origin" switch -q -c bot
bot=$(commit "$origin" "from a bot" --author='renovate[bot] <bot@example.invalid>')
g "$origin" switch -q -c long signed
filler=$(head -c 2000000 /dev/zero | tr '\0' x | fold -w 100)
long=$(commit "$origin" "long

${trailer}

${filler}")
g "$origin" switch -q -c topic main
unsigned=$(commit "$origin" "unsigned")
topic=$(commit "$origin" "signed on top

${trailer}")
g "$origin" switch -q main
g "$origin" merge -q --no-ff -m merge topic

expect "signed commits" "$origin" "$base" "$signed" pass
expect "an unsigned commit" "$origin" "$base" "$unsigned" fail
expect "an unsigned bot commit" "$origin" "$base" "$bot" pass
expect "an empty range" "$origin" "$base" "$base" pass
expect "an empty base" "$origin" "" "$signed" fail
expect "an empty head" "$origin" "$base" "" fail
expect "an empty base and head" "$origin" "" "" fail
expect "a base the full clone lacks" "$origin" \
  1111111111111111111111111111111111111111 "$signed" fail
expect "a signed commit with a long body" "$origin" "$base" "$long" pass

git clone -q --depth 1 --branch signed "file://${origin}" "${work}/depth-1"
expect "a shallow clone without the base" "${work}/depth-1" "$base" "$signed" fail

# Both ends are in this clone, the unsigned commit between them is not.
git clone -q --depth 2 --branch main "file://${origin}" "${work}/depth-2"
expect "a shallow clone with a gap in the range" "${work}/depth-2" "$base" "$topic" fail

if [ "$failures" -ne 0 ]; then
  echo "dco: ${failures} of ${cases} cases failed"
  exit 1
fi
echo "dco: ${cases} cases passed"
