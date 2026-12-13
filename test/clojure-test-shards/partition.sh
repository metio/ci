#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs the partition step of clojure.yml's test-plan job, taken from the
# workflow itself, over fixture test trees, and checks what the test shards
# depend on: every matching namespace lands in exactly one shard, no shard is
# empty, the same files give the same shards, a namespace added later lands
# in a shard, helpers outside the pattern stay out, and a bad input fails the
# step instead of running a partial suite.
#
# Needs yq (mikefarah) and jq.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

yq '.jobs.test-plan.steps[] | select(.id == "partition") | .run' \
  "${root}/.github/workflows/clojure.yml" > "${work}/partition"
if [ ! -s "${work}/partition" ] || [ "$(head -n 1 "${work}/partition")" = null ]; then
  echo "::error::clojure.yml has no test-plan step with the id partition"
  exit 1
fi

failures=0
fail() {
  echo "::error::$*"
  failures=$((failures + 1))
}

# run DIR SHARDS PATHS [PATTERN] runs the step in DIR and leaves its matrix
# in ${work}/matrix; it returns the step's exit status.
run() {
  local dir=$1 status=0
  : > "${work}/output"
  : > "${work}/summary"
  (
    cd "$dir"
    SHARDS=$2 TEST_PATHS=$3 NS_PATTERN=${4:--test$} \
      GITHUB_OUTPUT="${work}/output" GITHUB_STEP_SUMMARY="${work}/summary" \
      bash "${work}/partition"
  ) > "${work}/log" 2>&1 || status=$?
  sed -n 's/^matrix=//p' "${work}/output" > "${work}/matrix"
  return "$status"
}

# namespaces prints the namespaces of every shard of the last run, sorted.
namespaces() {
  jq -r '.include[].namespaces | split(" ")[]' "${work}/matrix" | LC_ALL=C sort
}

# check NAME SHARDS EXPECTED... checks the last run made SHARDS non-empty
# shards that together hold each EXPECTED namespace exactly once.
check() {
  local name=$1 shards=$2
  shift 2
  if [ ! -s "${work}/matrix" ]; then
    fail "${name}: the step wrote no matrix:"
    cat "${work}/log"
    return
  fi
  printf '%s\n' "$@" | LC_ALL=C sort > "${work}/expected"
  namespaces > "${work}/actual"
  if ! cmp -s "${work}/expected" "${work}/actual"; then
    fail "${name}: the shards hold other namespaces than expected:"
    diff "${work}/expected" "${work}/actual" || true
  fi
  if [ "$(jq '.include | length' "${work}/matrix")" -ne "$shards" ]; then
    fail "${name}: expected ${shards} shards, got $(jq -c '.include' "${work}/matrix")"
  fi
  if [ "$(jq '[.include[] | select(.namespaces == "")] | length' "${work}/matrix")" -ne 0 ]; then
    fail "${name}: a shard is empty"
  fi
  if [ "$(jq --argjson n "$shards" '[.include[] | select(.of != $n)] | length' "${work}/matrix")" -ne 0 ]; then
    fail "${name}: a shard does not name ${shards} as the number of shards"
  fi
}

# A tree with tests of different sizes, a helper, a .cljc, metadata before
# the name, the name on the line after (ns, a namespace with map metadata,
# a second test root and a file with no ns form.
tree="${work}/tree"
mkdir -p "${tree}/test/app/nested" "${tree}/it/app"
filler() { awk -v n="$1" 'BEGIN { for (i = 0; i < n; i++) print ";; filler" }'; }
for ns in alpha beta gamma delta epsilon; do
  { echo "(ns app.${ns}-test (:require [clojure.test :refer [deftest]]))"; filler $((RANDOM % 50 + 1)); } \
    > "${tree}/test/app/${ns}_test.clj"
done
echo '(ns app.harness)' > "${tree}/test/app/harness.clj"
echo '(ns app.shared-test)' > "${tree}/test/app/shared_test.cljc"
printf '(ns ^:integration ^:slow\n  app.nested.meta-test\n  (:require [clojure.test]))\n' > "${tree}/test/app/nested/meta_test.clj"
printf '(ns\n  app.nested.newline-test)\n' > "${tree}/test/app/nested/newline_test.clj"
echo '(ns ^{:doc "map metadata"} app.nested.map-meta-test)' > "${tree}/test/app/nested/map_meta_test.clj"
echo '(ns app.system-test)' > "${tree}/it/app/system_test.clj"
echo '{:not "a namespace"}' > "${tree}/test/app/data.clj"
expected=(app.alpha-test app.beta-test app.gamma-test app.delta-test app.epsilon-test
  app.shared-test app.nested.meta-test app.nested.newline-test app.nested.map-meta-test)

for shards in 1 2 3 4 9; do
  if run "$tree" "$shards" test; then
    check "${shards} shards" "$shards" "${expected[@]}"
  else
    fail "${shards} shards: the step failed:"
    cat "${work}/log"
  fi
done

run "$tree" 3 "test it/" || fail "two test paths: the step failed"
check "two test paths" 3 "${expected[@]}" app.system-test

run "$tree" 4 test
cp "${work}/matrix" "${work}/first"
run "$tree" 4 test
cmp -s "${work}/first" "${work}/matrix" || fail "the same files gave different shards"

# Weighted by size, the heaviest namespace has a shard of its own once
# there are enough shards to balance the rest.
filler 2000 >> "${tree}/test/app/alpha_test.clj"
run "$tree" 3 test
if [ "$(jq -r '.include[] | select(.namespaces | split(" ") | index("app.alpha-test")) | .namespaces' "${work}/matrix")" != app.alpha-test ]; then
  fail "the heaviest namespace shares its shard: $(jq -c '.include' "${work}/matrix")"
fi

echo '(ns app.zeta-test)' > "${tree}/test/app/zeta_test.clj"
run "$tree" 4 test || fail "a namespace added later: the step failed"
check "a namespace added later" 4 "${expected[@]}" app.zeta-test

run "$tree" 20 test || fail "more shards than namespaces: the step failed"
check "more shards than namespaces" 10 "${expected[@]}" app.zeta-test

run "$tree" 2 test '-test$|harness$' || fail "a wider pattern: the step failed"
check "a wider pattern" 2 "${expected[@]}" app.zeta-test app.harness

for bad in 0 -1 2.5 four ''; do
  if run "$tree" "$bad" test; then
    fail "test-shards '${bad}' did not fail the step"
  fi
done
if run "$tree" 2 missing; then
  fail "a missing test path did not fail the step"
fi
if run "$tree" 2 test 'no-such-namespace$'; then
  fail "a pattern no namespace matches did not fail the step"
fi

if [ "$failures" -ne 0 ]; then
  echo "${failures} checks of the test shard partition failed"
  exit 1
fi
echo "the test shard partition holds every namespace exactly once in every case"
