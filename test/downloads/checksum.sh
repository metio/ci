#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs the install step of release-notes and policy-check, taken from their
# action.yml, against local archives and checks that each installs a binary
# only when the archive's bytes match the pinned SHA-256. A fake curl serves the
# archive in place of the release asset, and a fake sudo installs into a
# scratch directory in place of /usr/local/bin.
#
# Needs yq (mikefarah), tar and sha256sum or shasum.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "${work}/fake"
cat > "${work}/fake/curl" <<'EOF'
#!/usr/bin/env bash
# Writes $FAKE_ASSET to the file named by -o, ignoring the URL.
set -euo pipefail
while [ "$#" -gt 0 ]; do
  if [ "$1" = -o ]; then cp "$FAKE_ASSET" "$2"; exit 0; fi
  shift
done
exit 1
EOF
cat > "${work}/fake/sudo" <<'EOF'
#!/usr/bin/env bash
# Runs the command with /usr/local/bin replaced by $FAKE_BIN.
set -euo pipefail
args=()
for a in "$@"; do args+=("${a//\/usr\/local\/bin/$FAKE_BIN}"); done
exec "${args[@]}"
EOF
chmod +x "${work}/fake/curl" "${work}/fake/sudo"

sha256() {
  if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum --algorithm 256 "$1"; fi | cut -d ' ' -f 1
}

# archive OUT DIR FILE makes the tar.gz OUT holding DIR/FILE, or FILE alone
# when DIR is empty, as the conftest asset holds it; FILE is a script printing
# the archive's name. GNU tar does not match a member ./conftest by the
# name conftest, so the member names follow the real assets exactly.
archive() {
  local out=$1 dir=$2 file=$3 src
  src=$(mktemp -d "${work}/src.XXXXXX")
  mkdir -p "${src}/${dir}"
  printf '#!/bin/sh\necho %s\n' "$out" > "${src}/${dir}/${file}"
  chmod +x "${src}/${dir}/${file}"
  if [ -n "$dir" ]; then tar -czf "$out" -C "$src" "${dir}/${file}"; else tar -czf "$out" -C "$src" "$file"; fi
}

failures=0
cases=0

# expect NAME ACTION BINARY ASSET WANT VAR=VALUE... runs the install step of
# ACTION with ASSET served as the release asset and the given environment, and
# checks it exits 0 and installs BINARY (WANT=installed) or fails and installs
# nothing (WANT=refused).
expect() {
  local name=$1 action=$2 binary=$3 asset=$4 want=$5 status=0 got
  shift 5
  cases=$((cases + 1))
  local bin="${work}/bin-${cases}"
  mkdir -p "$bin"
  yq '.runs.steps[] | select(.id == "install") | .run' \
    "${root}/${action}/action.yml" > "${work}/install"
  if [ ! -s "${work}/install" ] || [ "$(head -n 1 "${work}/install")" = null ]; then
    echo "::error::${action}/action.yml has no step with the id install"
    failures=$((failures + 1))
    return
  fi
  env "$@" FAKE_ASSET="$asset" FAKE_BIN="$bin" PATH="${work}/fake:${bin}:${PATH}" \
    bash "${work}/install" > "${work}/log" 2>&1 || status=$?
  if [ "$status" -eq 0 ] && [ -x "${bin}/${binary}" ]; then got=installed
  elif [ "$status" -ne 0 ] && [ ! -e "${bin}/${binary}" ]; then got=refused
  else got="status ${status}, binary $([ -e "${bin}/${binary}" ] && echo present || echo absent)"
  fi
  if [ "$got" != "$want" ]; then
    echo "::error::${name}: ${got}, want ${want}"
    cat "${work}/log"
    failures=$((failures + 1))
  fi
}

archive "${work}/git-cliff.tar.gz" git-cliff-9.9.9 git-cliff
archive "${work}/git-cliff-tampered.tar.gz" git-cliff-9.9.9 git-cliff
archive "${work}/conftest.tar.gz" "" conftest
archive "${work}/conftest-tampered.tar.gz" "" conftest
cliff_sum=$(sha256 "${work}/git-cliff.tar.gz")
conftest_sum=$(sha256 "${work}/conftest.tar.gz")

expect "git-cliff with the pinned bytes" release-notes git-cliff \
  "${work}/git-cliff.tar.gz" installed \
  GIT_CLIFF_VERSION=9.9.9 GIT_CLIFF_SHA256="$cliff_sum"
expect "git-cliff with other bytes" release-notes git-cliff \
  "${work}/git-cliff-tampered.tar.gz" refused \
  GIT_CLIFF_VERSION=9.9.9 GIT_CLIFF_SHA256="$cliff_sum"
expect "git-cliff without a digest" release-notes git-cliff \
  "${work}/git-cliff.tar.gz" refused \
  GIT_CLIFF_VERSION=9.9.9 GIT_CLIFF_SHA256=
expect "conftest with the pinned bytes" policy-check conftest \
  "${work}/conftest.tar.gz" installed \
  CONFTEST_VERSION=9.9.9 CONFTEST_SHA256="$conftest_sum"
expect "conftest with other bytes" policy-check conftest \
  "${work}/conftest-tampered.tar.gz" refused \
  CONFTEST_VERSION=9.9.9 CONFTEST_SHA256="$conftest_sum"
expect "conftest without a digest" policy-check conftest \
  "${work}/conftest.tar.gz" refused \
  CONFTEST_VERSION=9.9.9 CONFTEST_SHA256=

if [ "$failures" -gt 0 ]; then
  echo "${failures} of ${cases} cases failed"
  exit 1
fi
echo "all ${cases} cases passed"
