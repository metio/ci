#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs the check step of needs-release, taken from its action.yml, in scratch
# repositories and checks its answer. The paths input holds git pathspecs: a
# pattern such as *.edn must reach git unexpanded, so a file deleted since the
# last tag still matches it although the working tree no longer holds it.
#
# Needs yq (mikefarah) and git.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

yq '.runs.steps[] | select(.id == "check") | .run' \
  "${root}/needs-release/action.yml" > "${work}/check"
if [ ! -s "${work}/check" ] || [ "$(head -n 1 "${work}/check")" = null ]; then
  echo "::error::needs-release/action.yml has no step with the id check"
  exit 1
fi

failures=0
cases=0

# repo NAME FILE... creates a repository holding the given files, commits
# them and tags the commit 1; it prints the repository's directory.
repo() {
  local dir="${work}/$1" file
  shift
  mkdir -p "$dir"
  git -C "$dir" init -q
  for file in "$@"; do
    mkdir -p "$(dirname "${dir}/${file}")"
    echo "$file" > "${dir}/${file}"
  done
  git -C "$dir" add -A
  commit "$dir" initial
  git -C "$dir" tag 1
  printf '%s' "$dir"
}

commit() {
  git -C "$1" -c user.name=test -c user.email=test@example.invalid \
    -c commit.gpgsign=false commit -q --allow-empty -m "$2"
}

# expect NAME DIR PATHS NEEDED runs the step in DIR with PATHS and checks it
# answers NEEDED.
expect() {
  local name=$1 dir=$2 paths=$3 want=$4 got status=0
  cases=$((cases + 1))
  : > "${work}/output"
  (cd "$dir" && PATHS=$paths TAG_MATCH= GITHUB_OUTPUT="${work}/output" \
    bash "${work}/check") > "${work}/log" 2>&1 || status=$?
  got=$(sed -n 's/^needed=//p' "${work}/output")
  if [ "$status" -ne 0 ] || [ "$got" != "$want" ]; then
    echo "::error::${name}: needed=${got:-<none>} (status ${status}), want ${want}"
    cat "${work}/log"
    failures=$((failures + 1))
  fi
}

dir=$(repo deleted a.edn b.edn LICENSES/x)
git -C "$dir" rm -q b.edn
commit "$dir" "remove b.edn"
expect "a deleted file matching a pattern" "$dir" "*.edn LICENSES" true

dir=$(repo deleted-nested src/a.edn src/b.edn other)
git -C "$dir" rm -q src/b.edn
commit "$dir" "remove src/b.edn"
expect "a deleted file matching a nested pattern" "$dir" "src/*.edn" true

dir=$(repo deleted-last a.edn LICENSES/x)
git -C "$dir" rm -q a.edn
commit "$dir" "remove a.edn"
expect "the last file matching a pattern deleted" "$dir" "*.edn LICENSES" true

dir=$(repo modified a.edn b.edn)
echo changed > "${dir}/b.edn"
git -C "$dir" add b.edn
commit "$dir" "change b.edn"
expect "a modified file matching a pattern" "$dir" "*.edn" true

dir=$(repo deleted-directory-file a.edn LICENSES/x LICENSES/y)
git -C "$dir" rm -q LICENSES/y
commit "$dir" "remove LICENSES/y"
expect "a deleted file under a directory" "$dir" "*.edn LICENSES" true

dir=$(repo outside a.edn README.md)
git -C "$dir" rm -q README.md
commit "$dir" "remove README.md"
expect "a deleted file outside the paths" "$dir" "*.edn LICENSES" false

dir=$(repo unchanged a.edn)
commit "$dir" "nothing"
expect "no change since the tag" "$dir" "*.edn" false

dir="${work}/untagged"
mkdir -p "$dir"
git -C "$dir" init -q
echo a > "${dir}/a.edn"
git -C "$dir" add -A
commit "$dir" initial
expect "no prior release" "$dir" "*.edn" true

if [ "$failures" -ne 0 ]; then
  echo "needs-release: ${failures} of ${cases} cases failed"
  exit 1
fi
echo "needs-release: ${cases} cases passed"
