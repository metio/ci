#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Checks how the reusable workflows key and save their caches.
#
# actions/cache skips the save on an exact key hit, so a cache saved
# incomplete or stale stays that way until the key changes:
#
# - a cache holding a cargo target/ directory must be keyed on the toolchain
#   pin, because cargo rebuilds every artifact another rustc compiled;
# - of the jobs sharing one key in golang.yml or maven.yml, exactly one may
#   save it (actions/cache), the one resolving the most; the others restore
#   only (actions/cache/restore), so a shorter job resolving less never wins
#   the key.
#
# Needs yq (mikefarah).
set -euo pipefail

command -v yq >/dev/null || { echo "::error::yq is not on PATH"; exit 1; }

root=$(git rev-parse --show-toplevel)
workflows="${root}/.github/workflows"
failures=0

fail() {
  echo "::error::$1"
  failures=$((failures + 1))
}

# Prints "<job> <uses> <key>" for every cache step of a workflow; the key is
# reduced to its literal prefix before the first expression, which names the
# cache the jobs share.
cache_steps() {
  yq '.jobs | to_entries | .[] | .key as $job | .value.steps[]
      | select(.uses // "" | test("^actions/cache(/restore)?@"))
      | $job + " " + (.uses | sub("@.*$"; "")) + " " + (.with.key | sub("\$\{\{.*$"; ""))' "$1"
}

rust="${workflows}/rust.yml"
targets=0
for job in $(yq '.jobs | keys | .[]' "$rust"); do
  keys=$(J="$job" yq '.jobs[strenv(J)].steps[]
      | select(.uses // "" | test("^actions/cache(/restore)?@"))
      | select(.with.path | test("(^|\n)target(\n|$)")) | .with.key' "$rust")
  [ -n "$keys" ] || continue
  targets=$((targets + 1))
  if ! printf '%s\n' "$keys" | grep -q 'rust-toolchain'; then
    fail "rust.yml job ${job} caches target/ under a key without the toolchain pin: ${keys}"
  fi
done
[ "$targets" -ge 2 ] || fail "expected the test and lint jobs of rust.yml to cache target/, found ${targets}"

for name in golang maven; do
  steps=$(cache_steps "${workflows}/${name}.yml")
  prefixes=$(printf '%s\n' "$steps" | awk '{print $3}' | sort -u)
  shared=0
  for prefix in $prefixes; do
    jobs=$(printf '%s\n' "$steps" | awk -v p="$prefix" '$3 == p' | wc -l | tr -d ' ')
    [ "$jobs" -ge 2 ] || continue
    shared=$((shared + 1))
    savers=$(printf '%s\n' "$steps" | awk -v p="$prefix" '$3 == p && $2 == "actions/cache" {print $1}')
    count=$(printf '%s' "$savers" | grep -c . || true)
    if [ "$count" -ne 1 ]; then
      fail "${name}.yml: ${count} jobs save the shared key ${prefix}* ($(echo $savers)); exactly one may"
    fi
  done
  [ "$shared" -ge 1 ] || fail "expected ${name}.yml to share a cache key between jobs"
done

[ "$failures" -eq 0 ] || exit 1
echo "every target/ cache is keyed on the toolchain and every shared key has one saver"
