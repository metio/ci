#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Renders the next unsigned release manifest from the releases of a list of
# repositories, with the evidence a signer needs beside it. The README section
# release-manifest states the format, the two input files and the output.
#
# Usage: candidate.sh --channel OWNER/REPO --repositories FILE --directory DIR
#                     [--exclusions FILE] [--settle MINUTES]
#
# Exits 0 when the candidate was written, 1 when no candidate can be rendered
# and 2 when the call or an input file is wrong. RELEASE_MANIFEST_NOW, in epoch
# seconds, replaces the clock in tests. Needs gh with a token, cosign, jq, and
# sha256sum or shasum. Runs under bash 3.2.
set -euo pipefail
export LC_ALL=C

# How far a bundle's log time may lie before and after the publication of its
# release. A bundle proves who signed a file, not for which release: a pair
# copied from an old release verifies as well, and only its log time tells.
span_before=600
span_after=60
attempts=3

here=$(cd "$(dirname "$0")" && pwd)

usage() {
  echo "::error::$*" >&2
  echo "Usage: candidate.sh --channel OWNER/REPO --repositories FILE --directory DIR [--exclusions FILE] [--settle MINUTES]" >&2
  exit 2
}

die() {
  echo "::error::$*" >&2
  exit 1
}

channel='' repositories='' exclusions='' directory='' settle=10
while [ $# -gt 0 ]; do
  case "$1" in
    --channel | --repositories | --exclusions | --directory | --settle)
      [ $# -ge 2 ] && [ -n "$2" ] || usage "$1 needs a value"
      case "$1" in
        --channel) channel=$2 ;;
        --repositories) repositories=$2 ;;
        --exclusions) exclusions=$2 ;;
        --directory) directory=$2 ;;
        --settle) settle=$2 ;;
      esac
      shift 2
      ;;
    *) usage "unknown argument $1" ;;
  esac
done
[[ $channel =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || usage "--channel takes OWNER/REPO"
[ -n "$repositories" ] || usage "--repositories is required"
[ -n "$directory" ] || usage "--directory is required"
[[ $settle =~ ^[1-9][0-9]{0,4}$ ]] || usage "--settle takes whole minutes from 1 to 99999"
for file in "$repositories" ${exclusions:+"$exclusions"}; do
  [ -f "$file" ] && [ -r "$file" ] || usage "cannot read ${file}"
done
if [ -e "$directory" ] && { [ ! -d "$directory" ] || [ -n "$(ls -A "$directory")" ]; }; then
  usage "${directory} is not an empty directory"
fi
for tool in gh cosign jq; do
  command -v "$tool" > /dev/null || usage "${tool} is not on PATH"
done
now=${RELEASE_MANIFEST_NOW:-$(date -u +%s)}
[[ $now =~ ^[0-9]+$ ]] || usage "RELEASE_MANIFEST_NOW takes epoch seconds"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage="${work}/stage"
mkdir -p "$stage"

sha256() {
  if command -v sha256sum > /dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d ' ' -f 1
}

# epoch INSTANT prints the epoch seconds of a real date in the manifest's form.
epoch() {
  [[ $1 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
  jq -rn --arg t "$1" '$t | fromdate | if todate == $t then . else error("no such date") end' 2> /dev/null
}

# is_name WORD succeeds when WORD can be a part of a manifest path.
is_name() {
  [[ $1 =~ ^[A-Za-z0-9._+-]+$ ]] && [ "$1" != . ] && [ "$1" != .. ]
}

# retry OUT COMMAND... runs COMMAND with its output in OUT, which holds the
# output of the last attempt only.
retry() {
  local out=$1 attempt
  shift
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    if "$@" > "$out" 2> "${work}/stderr"; then return 0; fi
    if [ "$attempt" -lt "$attempts" ]; then sleep $((attempt * 5)); fi
  done
  cat "${work}/stderr" >&2
  return 1
}

# releases REPOSITORY FILE writes every published release of REPOSITORY to
# FILE, one JSON object per line. A release that moved to the next page while
# the pages were read appears once.
releases() {
  retry "${work}/pages" gh api --paginate "repos/$1/releases?per_page=100" ||
    die "cannot list the releases of $1"
  jq -cs 'flatten | unique_by(.id) | sort_by(.published_at)[]
    | select((.draft or .prerelease) | not)
    | {tag: .tag_name, published_at, assets: [.assets[] | select(.state == "uploaded") | .name]}' \
    "${work}/pages" > "$2" || die "cannot read the releases of $1"
}

# has RELEASE ASSET succeeds when the release carries the asset.
has() {
  jq -e --arg name "$2" '.assets | index($name) != null' <<< "$1" > /dev/null
}

# download REPOSITORY TAG DIR ASSET... fetches assets of one release in one
# call, since each call reads the release again and counts against the token's
# rate limit. A pattern is a glob, and no name that is_name accepts holds a
# wildcard.
download() {
  local repository=$1 tag=$2 dir=$3 asset
  local patterns=()
  shift 3
  for asset in "$@"; do patterns+=(--pattern "$asset"); done
  mkdir -p "$dir"
  retry /dev/null gh release download --repo "$repository" --dir "$dir" --clobber "${patterns[@]}" -- "$tag" ||
    die "cannot download $* of ${repository} ${tag}"
  for asset in "$@"; do
    [ -f "${dir}/${asset}" ] || die "the download of ${asset} of ${repository} ${tag} left no file"
  done
}

# The list: one line "<repo> <asset> <since>" per repository.
: > "${work}/repositories"
number=0
while read -r repo asset since rest || [ -n "$repo" ]; do
  number=$((number + 1))
  case "$repo" in "" | "#"*) continue ;; esac
  [ -n "$since" ] && [ -z "$rest" ] || usage "${repositories}: line ${number} is not <repo> <asset> <since>"
  is_name "$repo" || usage "${repositories}: line ${number} names no repository"
  is_name "${asset//"{version}"/0}" || usage "${repositories}: line ${number} names no asset"
  start=$(epoch "$since") || usage "${repositories}: line ${number} has no instant YYYY-MM-DDTHH:MM:SSZ"
  if cut -d ' ' -f 1 "${work}/repositories" | grep -xF -- "$repo" > /dev/null; then
    usage "${repositories}: line ${number} lists ${repo} again"
  fi
  printf '%s %s %s\n' "$repo" "$asset" "$start" >> "${work}/repositories"
done < "$repositories"
[ -s "${work}/repositories" ] || usage "${repositories} lists no repository"

# The exclusions: one line "<repo> <tag> <reason>" per release.
: > "${work}/exclusions"
if [ -n "$exclusions" ]; then
  number=0
  while read -r repo tag reason || [ -n "$repo" ]; do
    number=$((number + 1))
    case "$repo" in "" | "#"*) continue ;; esac
    [ -n "$reason" ] || usage "${exclusions}: line ${number} is not <repo> <tag> <reason>"
    printf '%s %s %s\n' "$repo" "$tag" "$reason" >> "${work}/exclusions"
  done < "$exclusions"
fi

# excluded REPO TAG prints the reason when the release is excluded. Both are
# compared as strings, so a dot in a tag is a dot.
excluded() {
  local repo tag reason
  while read -r repo tag reason; do
    if [ "$repo" = "$1" ] && [ "$tag" = "$2" ]; then
      printf '%s\n' "$reason"
      return 0
    fi
  done < "${work}/exclusions"
  return 1
}

# The predecessor is the end of a gapless chain of complete releases. GitHub's
# latest release is whichever the channel marked so, and proves no chain.
releases "$channel" "${work}/channel"
: > "${work}/chain"
while IFS= read -r release <&3; do
  tag=$(jq -r .tag <<< "$release")
  [[ $tag =~ ^manifest-([1-9][0-9]{0,8})(\.[1-9][0-9]*)?$ ]] || continue
  found=${BASH_REMATCH[1]}
  if has "$release" manifest && has "$release" manifest.mldsa87-p384.sig &&
    has "$release" manifest.slh-dsa-sha2-256s.sig; then
    printf '%s %s\n' "$found" "$tag" >> "${work}/chain"
  else
    echo "::warning::${channel} ${tag} lacks one of the three manifest assets and is ignored"
  fi
done 3< "${work}/channel"
sort -n "${work}/chain" > "${work}/chain.sorted"
last=0 last_tag=''
while read -r found tag; do
  [ "$found" -ne "$last" ] || die "${channel} publishes sequence ${found} twice: ${last_tag} and ${tag}"
  [ "$found" -eq $((last + 1)) ] || die "${channel} has no complete release of sequence $((last + 1))"
  last=$found last_tag=$tag
done < "${work}/chain.sorted"

previous=none previous_epoch=0
if [ "$last" -gt 0 ]; then
  download "$channel" "$last_tag" "${work}/predecessor" manifest
  mv "${work}/predecessor/manifest" "${stage}/previous"
  bash "${here}/check.sh" --format-only "${stage}/previous" > /dev/null ||
    die "the manifest of ${channel} ${last_tag} is malformed"
  [ "$(sed -n 's/^sequence //p' "${stage}/previous")" = "$last" ] ||
    die "the manifest of ${channel} ${last_tag} carries another sequence"
  previous=$(sha256 "${stage}/previous")
  previous_epoch=$(epoch "$(sed -n 's/^instant //p' "${stage}/previous")")
fi

instant_epoch=$((now - settle * 60))
[ "$instant_epoch" -gt "$previous_epoch" ] ||
  die "the new instant, ${settle} minutes ago, is not after the previous manifest's"
instant=$(jq -rn --argjson t "$instant_epoch" '$t | todate')

problems=0
problem() {
  echo "::error::$*" >&2
  problems=$((problems + 1))
}

# log_entry BUNDLE prints the log time and log index of a bundle with one log
# entry. cosign also accepts the older bundle format and ignores what it does
# not know in there, so a file in that format could carry any log time in a
# verificationMaterial nobody verified: only the exact keys of the format whose
# log time cosign checks are read.
log_entry() {
  jq -ers 'select(length == 1) | .[0]
    | select(keys == ["mediaType", "messageSignature", "verificationMaterial"])
    | .verificationMaterial.tlogEntries | select(length == 1) | .[0]
    | [.integratedTime, .logIndex] | map(tostring)
    | select(all(.[]; test("^[1-9][0-9]{0,14}$"))) | join(" ")' "$1" 2> /dev/null
}

# judge REPO ASSET RELEASE verifies one release and records it, or the reasons
# it cannot be listed.
judge() {
  local repo=$1 asset=$2 release=$3 tag published published_epoch path dir entry logged index lead twin
  tag=$(jq -r .tag <<< "$release")
  published=$(jq -r .published_at <<< "$release")
  published_epoch=$(epoch "$published") || die "metio/${repo} has a release without a publication date"
  if ! is_name "$tag"; then
    problem "metio/${repo} $(printf '%q' "$tag"): the tag cannot stand in a manifest"
    return 0
  fi
  asset=${asset//"{version}"/$tag}
  path="metio/${repo}/${tag}/${asset}"
  dir="${stage}/metio/${repo}/${tag}"
  has "$release" "$asset" || problem "${path}: the release lacks the asset"
  has "$release" "${asset}.bundle" || problem "${path}: the release lacks the bundle"
  if ! has "$release" "$asset" || ! has "$release" "${asset}.bundle"; then return 0; fi
  download "metio/${repo}" "$tag" "$dir" "$asset" "${asset}.bundle"
  if ! retry /dev/null cosign verify-blob "${dir}/${asset}" \
    --bundle "${dir}/${asset}.bundle" \
    --certificate-identity "https://github.com/metio/${repo}/.github/workflows/release.yml@refs/heads/main" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com; then
    problem "${path}: cosign refuses the bundle"
    return 0
  fi
  if ! entry=$(log_entry "${dir}/${asset}.bundle"); then
    problem "${path}: the bundle has no single log entry with a time and an index"
    return 0
  fi
  logged=${entry% *} index=${entry#* }
  lead=$((published_epoch - logged))
  if [ "$lead" -gt "$span_before" ] || [ "$lead" -lt "-${span_after}" ]; then
    problem "${path}: signed ${lead} s before its publication, outside ${span_before} s before to ${span_after} s after"
    return 0
  fi
  twin=$(awk -F '\t' -v index_="$index" '$4 "" == index_ "" { print $1; exit }' "${work}/releases.tsv")
  if [ -n "$twin" ]; then
    problem "${path}: shares log entry ${index} with ${twin}"
    return 0
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$path" "$published" "$(jq -rn --argjson t "$logged" '$t | todate')" \
    "$index" "$(sha256 "${dir}/${asset}")" >> "${work}/releases.tsv"
}

: > "${work}/releases.tsv"
while read -r repo asset since <&4; do
  releases "metio/${repo}" "${work}/published"
  after=$since
  if [ "$previous_epoch" -gt "$after" ]; then after=$previous_epoch; fi
  jq -c --argjson after "$after" --argjson until "$instant_epoch" \
    'select((.published_at | fromdate) as $t | $t > $after and $t <= $until)' \
    "${work}/published" > "${work}/window" || die "cannot read the publication dates of metio/${repo}"
  while IFS= read -r release <&3; do
    tag=$(jq -r .tag <<< "$release")
    if reason=$(excluded "$repo" "$tag"); then
      echo "excluded metio/${repo} $(printf '%q' "$tag"): ${reason}"
      continue
    fi
    judge "$repo" "$asset" "$release"
  done 3< "${work}/window"
done 4< "${work}/repositories"
[ "$problems" -eq 0 ] || die "no candidate: ${problems} problems"

# The path comes first and a tab sorts before every character of a name, so the
# last key orders assets as the format asks.
sort -t / -k2,2 -k3,3 -k4,4 "${work}/releases.tsv" > "${stage}/releases.tsv"
{
  printf 'metio-release-manifest 1\nsequence %s\ninstant %s\nprevious %s\n' "$((last + 1))" "$instant" "$previous"
  awk -F '\t' '{ print $5 "  " $1 }' "${stage}/releases.tsv"
} > "${stage}/manifest"
if [ "$last" -gt 0 ]; then
  bash "${here}/check.sh" --any-age --previous "${stage}/previous" "${stage}/manifest"
else
  bash "${here}/check.sh" --any-age "${stage}/manifest"
fi

mkdir -p "$directory"
cp -R "${stage}/." "$directory/"
echo "wrote ${directory}/manifest"
