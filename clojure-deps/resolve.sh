#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs each command of PREPARE, one per line, until it succeeds or ATTEMPTS
# runs have failed. Maven Central answers bursts from the shared runner
# addresses with HTTP 429, sometimes for minutes, so a failed run waits
# before the next one: DELAY seconds, doubling after every failure, or the
# Retry-After the rate-limited host names when that is longer, never more
# than MAX_WAIT. tools.deps prints the URL it was refused but not the
# response headers, so Retry-After comes from a HEAD request to that URL.
#
# After the first failure every later run takes central from MIRROR through
# a user deps.edn in MIRROR_CONFIG, which tools.deps and the deps.clj inside
# babashka merge over the root configuration's central entry. CLJ_CONFIG
# also goes to GITHUB_ENV, so the later steps of the job resolve from the
# mirror too. An empty MIRROR keeps central.
#
# Must parse with bash 3.2, the bash of macOS runners.
set -uo pipefail

: "${PREPARE:?PREPARE names the commands to run}"
attempts=${ATTEMPTS:-4}
initial_delay=${DELAY:-15}
max_wait=${MAX_WAIT:-120}
mirror=${MIRROR:-}
mirror_config=${MIRROR_CONFIG:-${RUNNER_TEMP:-/tmp}/clojure-mirror}

for value in "$attempts" "$initial_delay" "$max_wait"; do
  case "$value" in
    '' | *[!0-9]*)
      echo "::error::attempts, delay and max-wait must be whole numbers, got '${value}'"
      exit 2
      ;;
  esac
done
[ "$attempts" -ge 1 ] || { echo "::error::attempts must be at least 1"; exit 2; }

log=$(mktemp)
trap 'rm -f "$log"' EXIT

# retry_after URL prints the seconds the host asks for in Retry-After, or
# nothing when it names none or the request fails.
retry_after() {
  local value seconds then now
  value=$(curl --silent --head --max-time 10 --output /dev/null --dump-header - "$1" 2> /dev/null |
    tr -d '\r' | awk 'tolower($1) == "retry-after:" { $1 = ""; sub(/^ /, ""); print }' | tail -n 1)
  case "$value" in
    '') return 0 ;;
    *[!0-9]*)
      # An HTTP date; only GNU date parses it, so macOS falls back to DELAY.
      then=$(date -u -d "$value" +%s 2> /dev/null) || return 0
      now=$(date -u +%s)
      seconds=$((then - now))
      [ "$seconds" -gt 0 ] && echo "$seconds"
      return 0
      ;;
    *) echo "$value" ;;
  esac
}

use_mirror() {
  mkdir -p "$mirror_config"
  printf '{:mvn/repos {"central" {:url "%s"}}}\n' "$mirror" > "${mirror_config}/deps.edn"
  export CLJ_CONFIG="$mirror_config"
  if [ -n "${GITHUB_ENV:-}" ]; then
    echo "CLJ_CONFIG=${mirror_config}" >> "$GITHUB_ENV"
  fi
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "mirror-used=true" >> "$GITHUB_OUTPUT"
  fi
}

mirrored=false
while IFS= read -r command; do
  [ -n "$(printf '%s' "$command" | tr -d ' \t')" ] || continue
  attempt=1
  delay=$initial_delay
  while :; do
    # stdin stays with the loop, which reads the next command from it.
    bash -c "$command" < /dev/null 2>&1 | tee "$log"
    status=${PIPESTATUS[0]}
    [ "$status" -eq 0 ] && break
    if [ "$attempt" -ge "$attempts" ]; then
      echo "::error::'${command}' failed ${attempt} times, the last with status ${status}"
      exit 1
    fi
    wait=$delay
    switching=false
    if [ -n "$mirror" ] && [ "$mirrored" = false ]; then
      switching=true
    fi
    refused=$(grep -oE 'HTTP 429 for https?://[^ ",]+' "$log" | tail -n 1 | sed 's/^HTTP 429 for //')
    if [ -n "$refused" ]; then
      case "$switching:$refused" in
        # The next run asks the mirror, so central's wait does not apply.
        true:https://repo1.maven.org/* | true:https://repo.maven.apache.org/*) ;;
        *)
          asked=$(retry_after "$refused")
          if [ -n "$asked" ] && [ "$asked" -gt "$wait" ]; then
            wait=$asked
          fi
          ;;
      esac
    fi
    [ "$wait" -gt "$max_wait" ] && wait=$max_wait
    if [ "$switching" = true ]; then
      use_mirror
      mirrored=true
      echo "::warning::'${command}' failed (attempt ${attempt} of ${attempts}), retrying from the Maven Central mirror in ${wait}s"
    else
      echo "::warning::'${command}' failed (attempt ${attempt} of ${attempts}), retrying in ${wait}s"
    fi
    sleep "$wait"
    attempt=$((attempt + 1))
    delay=$((delay * 2))
  done
done <<EOF
$PREPARE
EOF
