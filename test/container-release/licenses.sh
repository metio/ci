#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs container-release/licenses.sh over SPDX expressions it must accept and
# over values it must refuse, among them each way a value could add or
# override a label in the action's newline-separated label list.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
check="${root}/container-release/licenses.sh"
failed=0

accept=(
  "0BSD"
  "AGPL-3.0-or-later"
  "Apache-2.0 OR MIT"
  "(MIT AND BSD-2-Clause) OR GPL-2.0+"
  "GPL-2.0-only WITH Classpath-exception-2.0"
  "LicenseRef-metio-commercial"
  "DocumentRef-spdx-tool-1.2:LicenseRef-MIT-Style-2"
)
refuse=(
  ""
  " "
  " MIT"
  "MIT "
  "MIT  OR Apache-2.0"
  $'MIT\norg.opencontainers.image.vendor=evil'
  $'MIT\r'
  "MIT=x"
  'MIT ${{ github.token }}'
  'MIT $(id)'
  "MIT;id"
  "MIT,Apache-2.0"
  'MIT"'
  "MIT'"
  $'MIT\tOR Apache-2.0'
  "MIT # comment"
)

for value in "${accept[@]}"; do
  if ! LICENSES="$value" bash "$check" > /dev/null; then
    echo "refused a valid expression: $(printf '%q' "$value")"
    failed=1
  fi
done
for value in "${refuse[@]}"; do
  if LICENSES="$value" bash "$check" > /dev/null; then
    echo "accepted an invalid value: $(printf '%q' "$value")"
    failed=1
  fi
done
if LICENSES= bash -c 'unset LICENSES; bash "$1"' _ "$check" > /dev/null; then
  echo "accepted an unset LICENSES"
  failed=1
fi

[ "$failed" -eq 0 ] || exit 1
echo "licenses.sh: ${#accept[@]} accepted, $((${#refuse[@]} + 1)) refused"
