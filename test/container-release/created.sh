#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs the timestamp step of container-release, taken from its action.yml,
# and checks that it writes org.opencontainers.image.created as an RFC 3339
# date-time: a T between date and time, in UTC. The step also has to run
# with the BSD date of a macOS runner.
#
# Needs yq (mikefarah).
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

yq '.runs.steps[] | select(.id == "timestamp") | .run' \
  "${root}/container-release/action.yml" > "${work}/timestamp"
if [ ! -s "${work}/timestamp" ] || [ "$(head -n 1 "${work}/timestamp")" = null ]; then
  echo "::error::container-release/action.yml has no step with the id timestamp"
  exit 1
fi

: > "${work}/output"
status=0
GITHUB_OUTPUT="${work}/output" bash "${work}/timestamp" || status=$?
if [ "$status" -ne 0 ]; then
  echo "::error::the timestamp step exited with ${status}"
  exit 1
fi

lines=$(grep -c '^date=' "${work}/output" || true)
if [ "$lines" -ne 1 ]; then
  echo "::error::the timestamp step wrote ${lines} date= lines, want 1"
  cat "${work}/output"
  exit 1
fi
if ! grep -Eq '^date=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "${work}/output"; then
  echo "::error::the timestamp step wrote $(cat "${work}/output"), want an RFC 3339 UTC date-time"
  exit 1
fi
echo "ok: $(cat "${work}/output")"
