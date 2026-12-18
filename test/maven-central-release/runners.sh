#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Checks that every job of maven-central-release.yml calling an action that
# runs only on Linux x86_64 (calver formats with GNU date, release-notes
# installs an x86_64 Linux git-cliff) runs on ubuntu-latest, whatever runner
# the caller passes in runs-on.
#
# Needs yq (mikefarah).
set -euo pipefail

root=$(git rev-parse --show-toplevel)
workflow="${root}/.github/workflows/maven-central-release.yml"
linux_only='^metio/ci/(calver|release-notes)@'

failures=0
checked=0
for job in $(yq '.jobs | keys | .[]' "$workflow"); do
  uses=$(J="$job" yq '.jobs[strenv(J)].steps[].uses // ""' "$workflow")
  if ! printf '%s\n' "$uses" | grep -qE "$linux_only"; then
    continue
  fi
  checked=$((checked + 1))
  runner=$(J="$job" yq '.jobs[strenv(J)].runs-on' "$workflow")
  if [ "$runner" != ubuntu-latest ]; then
    echo "::error::job ${job} calls a Linux x86_64 action but runs on '${runner}'"
    failures=$((failures + 1))
  fi
done

if [ "$checked" -lt 2 ]; then
  echo "::error::expected the gate and github jobs to call calver and release-notes, found ${checked} such jobs"
  exit 1
fi
[ "$failures" -eq 0 ] || exit 1
echo "every Linux x86_64 job runs on ubuntu-latest (${checked} checked)"
