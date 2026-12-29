#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs release-manifest/check.sh over every line of cases.tsv: the verdict must
# be the one named, and a refusal must state the reason named, so an example
# broken in a second way does not pass for the first. Wrong calls must exit 2.
#
# Runs check.sh with the bash that runs this test. Needs jq.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
here="${root}/test/release-manifest"
check="${root}/release-manifest/check.sh"
examples="${here}/examples"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cases=0
failures=0
fail() {
  echo "::error::$*"
  failures=$((failures + 1))
}

# A checkout that normalises line endings, or an editor that strips control
# characters, would leave examples that no longer show what they are for.
bytes() { tr -cd "$2" < "${examples}/$1" | wc -c | tr -d ' '; }
if [ "$(bytes crlf '\r')" -ne 4 ] || [ "$(bytes nul-byte '\000')" -ne 1 ]; then
  echo "::error::the crlf or the nul-byte example lost its bytes"
  exit 1
fi

# run NOW ARG... runs check.sh and leaves its exit status in status.
run() {
  local now=$1
  shift
  cases=$((cases + 1))
  status=0
  RELEASE_MANIFEST_NOW=$now "$BASH" "$check" "$@" > "${work}/log" 2>&1 || status=$?
}

: > "${work}/used"
while IFS=$'\t' read -r example predecessor clock max_age verdict reason; do
  case "$example" in "" | "#"*) continue ;; esac
  printf '%s\n' "$example" >> "${work}/used"
  now=$(jq -rn --arg t "$clock" '$t | fromdate')
  if [ "$predecessor" = - ]; then
    run "$now" --max-age "$max_age" "${examples}/${example}"
  else
    run "$now" --max-age "$max_age" --previous "${examples}/${predecessor}" "${examples}/${example}"
  fi
  case "$verdict" in
    accept) want=0 text="signatures not judged" ;;
    refuse) want=1 text=$reason ;;
    *) fail "${example}: unknown verdict ${verdict}"; continue ;;
  esac
  if [ "$status" -ne "$want" ] || ! grep -qF -- "$text" "${work}/log"; then
    fail "${example} at ${clock}: exit ${status}, want ${want} with: ${text}"
    cat "${work}/log"
  fi
done < "${here}/cases.tsv"

for file in "$examples"/*; do
  grep -qxF -- "${file##*/}" "${work}/used" || fail "${file##*/} appears in no case"
done

# wrong NAME ARG... requires exit 2.
wrong() {
  local name=$1
  shift
  run 1796083200 "$@"
  [ "$status" -eq 2 ] || { fail "${name}: exit ${status}, want 2"; cat "${work}/log"; }
}
first="${examples}/first"
wrong "no manifest" --max-age 24
wrong "neither age option" "$first"
wrong "both age options" --any-age --max-age 24 "$first"
wrong "an age of zero" --max-age 0 "$first"
wrong "an age in words" --max-age day "$first"
wrong "an age without a value" --max-age
wrong "an absent manifest" --any-age "${examples}/absent"
wrong "an absent predecessor" --any-age --previous "${examples}/absent" "$first"
wrong "two manifests" --any-age "$first" "$first"
wrong "an unknown option" --any-age --force "$first"

run 1796083200 --any-age "$first"
[ "$status" -eq 0 ] || fail "--any-age refuses an example: exit ${status}"
run 1796083200 --format-only "${examples}/second"
[ "$status" -eq 0 ] || fail "--format-only refuses an example without its predecessor: exit ${status}"

echo "bash ${BASH_VERSION}: ${cases} cases, ${failures} failures"
[ "$failures" -eq 0 ]
