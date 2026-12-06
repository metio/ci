#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Accepts LICENSES only when it reads as an SPDX license expression: license
# ids, LicenseRef-/DocumentRef- references, WITH, AND, OR and parentheses,
# separated by single spaces. The value lands verbatim in a newline-separated
# label list, so a newline, an `=` or an expression could otherwise add or
# override a label. The check is a charset, not an SPDX parser: it keeps the
# value harmless and leaves the choice of license to the caller.
set -euo pipefail

value=${LICENSES-}
word='[A-Za-z0-9.:+()-]+'
re="^${word}( ${word})*\$"
if [ -z "$value" ]; then
  echo "::error::container-release: the licenses input is empty; give the SPDX license expression of the image, e.g. AGPL-3.0-or-later"
  exit 1
fi
if ! [[ $value =~ $re ]]; then
  echo "::error::container-release: the licenses input is not an SPDX license expression (letters, digits, . : + - ( ) separated by single spaces)"
  exit 1
fi
