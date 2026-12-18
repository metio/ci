#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Checks that maven-central-release.yml creates the release tag before the
# Maven Central deploy. needs-release and central-quota both read the tags and
# GitHub releases, so a deploy that lands without its tag is invisible to the
# next run, which deploys the same changes again and spends a second slot.
#
# The job creating the release must be a direct dependency of the deploying
# job and must not render release notes, so a failure to fetch git-cliff or
# render the notes cannot stand between the deploy and its tag.
#
# Needs yq (mikefarah).
set -euo pipefail

root=$(git rev-parse --show-toplevel)
workflow="${root}/.github/workflows/maven-central-release.yml"

jobs_running() {
  P="$1" yq '.jobs | to_entries | .[] | select(.value.steps[].run // "" | test(strenv(P))) | .key' "$workflow" | sort -u
}

tagger=$(jobs_running 'gh release create')
deployer=$(jobs_running '(?s)mvn .*\bdeploy\b')

if [ "$(printf '%s\n' "$tagger" | grep -c .)" -ne 1 ]; then
  echo "::error::expected exactly one job running gh release create, found: ${tagger:-none}"
  exit 1
fi
if [ "$(printf '%s\n' "$deployer" | grep -c .)" -ne 1 ]; then
  echo "::error::expected exactly one job running mvn deploy, found: ${deployer:-none}"
  exit 1
fi

failures=0
needs=$(J="$deployer" yq '[.jobs[strenv(J)].needs] | flatten | .[]' "$workflow")
if ! printf '%s\n' "$needs" | grep -qx "$tagger"; then
  echo "::error::job ${deployer} deploys to Maven Central without needing job ${tagger}, which creates the tag"
  failures=$((failures + 1))
fi
if J="$tagger" yq '.jobs[strenv(J)].steps[].uses // ""' "$workflow" | grep -q 'release-notes@'; then
  echo "::error::job ${tagger} renders release notes before tagging, so a notes failure blocks the tag"
  failures=$((failures + 1))
fi
[ "$failures" -eq 0 ] || exit 1
echo "job ${tagger} tags the release before job ${deployer} deploys it"
