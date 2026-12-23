#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Checks that the paths release.yml hands needs-release cover everything a
# release ships: .github/workflows, every top-level directory holding an
# action.yml, and every directory an action reads beside itself through its
# action path. A path left out means a change to it cuts no release. Controls
# drop one word from a scratch copy and require the check to report it.
#
# Needs yq (mikefarah) and git.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
release="${root}/.github/workflows/release.yml"
gate='.jobs.release.steps[] | select(.id == "gate") | .with.paths'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

failures=0
cases=0

# required prints every path the gate must list, one per line.
required() {
  local actions
  actions=$(git -C "$root" ls-files -- '*/action.yml' | grep -E '^[^/]+/action\.yml$' || true)
  if [ -z "$actions" ]; then
    echo "::error::no top-level directory holds an action.yml" >&2
    return 1
  fi
  {
    echo .github/workflows
    printf '%s\n' "$actions" | sed 's|/action\.yml$||'
    # shellcheck disable=SC2086
    (cd "$root" && grep -hoE '(github\.action_path \}\}|\$\{?GITHUB_ACTION_PATH\}?)/\.\./[A-Za-z0-9._-]+' $actions || true) |
      sed 's|.*/\.\./||'
  } | sort -u
}

# missing FILE prints every required path the gate of FILE leaves out.
missing() {
  local paths word
  paths=$(yq "$gate" "$1")
  if [ -z "$paths" ] || [ "$paths" = null ]; then
    echo "::error::$1 has no gate step with paths" >&2
    return 1
  fi
  required > "${work}/required"
  : > "${work}/listed"
  set -f
  # shellcheck disable=SC2086
  for word in $paths; do echo "$word" >> "${work}/listed"; done
  set +f
  while IFS= read -r word; do
    grep -qxF -- "$word" "${work}/listed" || echo "$word"
  done < "${work}/required"
}

cases=$((cases + 1))
gaps=$(missing "$release")
if [ -n "$gaps" ]; then
  failures=$((failures + 1))
  while IFS= read -r word; do
    echo "::error::release.yml's needs-release paths leave out ${word}"
  done <<< "$gaps"
fi

for drop in calver policy .github/workflows; do
  cases=$((cases + 1))
  DROP="$drop" yq "(${gate}) |= (split(\" \") | map(select(. != env(DROP))) | join(\" \"))" \
    "$release" > "${work}/release.yml"
  missing "${work}/release.yml" > "${work}/gaps"
  if ! grep -qxF -- "$drop" "${work}/gaps"; then
    failures=$((failures + 1))
    echo "::error::control: dropping ${drop} from paths went unreported"
  fi
done

echo "${cases} cases, ${failures} failures"
[ "$failures" -eq 0 ]
