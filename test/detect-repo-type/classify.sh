#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs the detect step of detect-repo-type, taken from its action.yml, in
# scratch modules and checks the type it reports. A package main file that
# the default build excludes (a go:generate helper behind //go:build ignore)
# builds no binary, so a module holding only such mains stays a library.
#
# Needs yq (mikefarah).
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

yq '.runs.steps[] | select(.id == "detect") | .run' \
  "${root}/detect-repo-type/action.yml" > "${work}/detect"
if [ ! -s "${work}/detect" ] || [ "$(head -n 1 "${work}/detect")" = null ]; then
  echo "::error::detect-repo-type/action.yml has no step with the id detect"
  exit 1
fi

failures=0
cases=0

# module NAME creates an empty directory holding a go.mod and prints it.
module() {
  local dir="${work}/$1"
  mkdir -p "$dir"
  printf 'module example.com/%s\n\ngo 1.24\n' "$1" > "${dir}/go.mod"
  printf '%s' "$dir"
}

# expect NAME DIR TYPE runs the step in DIR and checks it reports TYPE.
expect() {
  local name=$1 dir=$2 want=$3 got status=0
  cases=$((cases + 1))
  : > "${work}/output"
  (cd "$dir" && OVERRIDE='' GITHUB_OUTPUT="${work}/output" \
    bash "${work}/detect") > "${work}/log" 2>&1 || status=$?
  got=$(sed -n 's/^type=//p' "${work}/output")
  if [ "$status" -ne 0 ] || [ "$got" != "$want" ]; then
    echo "::error::${name}: type=${got:-<none>} (status ${status}), want ${want}"
    cat "${work}/log"
    failures=$((failures + 1))
  fi
}

dir=$(module lib)
printf 'package lib\n' > "${dir}/lib.go"
expect "a library" "$dir" go-library

dir=$(module generator)
printf 'package lib\n' > "${dir}/lib.go"
printf '//go:build ignore\n\npackage main\n\nfunc main() {}\n' > "${dir}/gen.go"
expect "a library with an ignored generator" "$dir" go-library

dir=$(module legacy-generator)
printf 'package lib\n' > "${dir}/lib.go"
printf '// Copyright\n\n// +build ignore\n\npackage main\n' > "${dir}/gen.go"
expect "a library with a +build ignore generator" "$dir" go-library

dir=$(module app)
mkdir -p "${dir}/cmd/app"
printf 'package main\n\nfunc main() {}\n' > "${dir}/cmd/app/main.go"
expect "an app" "$dir" go-app

dir=$(module linux-app)
printf '//go:build linux\n\npackage main\n\nfunc main() {}\n' > "${dir}/main.go"
expect "an app built for one platform" "$dir" go-app

dir=$(module app-and-generator)
printf '//go:build ignore\n\npackage main\n' > "${dir}/gen.go"
printf 'package main\n\nfunc main() {}\n' > "${dir}/main.go"
expect "an app with an ignored generator" "$dir" go-app

dir=$(module vendored)
printf 'package lib\n' > "${dir}/lib.go"
mkdir -p "${dir}/vendor/x" "${dir}/testdata"
printf 'package main\n' > "${dir}/vendor/x/main.go"
printf 'package main\n' > "${dir}/testdata/main.go"
expect "a library with vendored and fixture mains" "$dir" go-library

dir="${work}/other"
mkdir -p "$dir"
expect "no go.mod" "$dir" other

if [ "$failures" -ne 0 ]; then
  echo "detect-repo-type: ${failures} of ${cases} cases failed"
  exit 1
fi
echo "detect-repo-type: ${cases} cases passed"
