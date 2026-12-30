#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs release-manifest/candidate.sh against releases this test writes itself:
# stubs of gh, cosign and sleep come first on PATH. A release must be listed
# exactly when it falls into the window and its evidence holds, and a run with
# one release that cannot be listed must write nothing.
#
# Runs candidate.sh with the bash that runs this test. Needs jq.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
candidate="${root}/release-manifest/candidate.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export FIXTURES="${work}/fixtures"

cases=0
failures=0
fail() {
  echo "::error::${name}: $*"
  failures=$((failures + 1))
  sed 's/^/    /' "${work}/log"
}

mkdir -p "${work}/bin"
# gh answers a listing with one array per page, as gh does with --paginate, and
# copies assets. Each call takes one line off FIXTURES/broken and fails while
# there was one.
cat > "${work}/bin/gh" <<'STUB'
#!/bin/sh
set -eu
echo "$*" >> "$FIXTURES/calls"
if [ -s "$FIXTURES/broken" ]; then
  sed 1d "$FIXTURES/broken" > "$FIXTURES/broken.new"
  mv "$FIXTURES/broken.new" "$FIXTURES/broken"
  echo '[{"id": 99, "half": '
  echo "gh: HTTP 502" >&2
  exit 1
fi
case "$1 $2" in
  "api --paginate")
    repo=${3#repos/}
    repo=${repo%/releases?per_page=100}
    [ -d "$FIXTURES/$repo" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    for page in 1 2; do
      if [ -f "$FIXTURES/$repo/page$page" ]; then jq -s . "$FIXTURES/$repo/page$page"; else echo '[]'; fi
    done
    ;;
  "release download")
    [ "$3 $5 $7" = "--repo --dir --clobber" ] || { echo "gh stub: $*" >&2; exit 1; }
    for tag in "$@"; do :; done
    from="$FIXTURES/$4/assets/$tag" to=$6
    shift 7
    while [ "$1" = --pattern ]; do
      cp "$from/$2" "$to/$2"
      shift 2
    done
    [ "$*" = "-- $tag" ] || { echo "gh stub: unexpected end: $*" >&2; exit 1; }
    ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 1 ;;
esac
STUB
# cosign refuses a bundle whose signature is "refused", and any identity but
# that of the repository the file belongs to.
cat > "${work}/bin/cosign" <<'STUB'
#!/bin/sh
set -eu
repo=${2#*/stage/metio/}
repo=${repo%%/*}
[ "$1 $3 $4 $5 $6 $7 $8" = "verify-blob --bundle $2.bundle --certificate-identity https://github.com/metio/$repo/.github/workflows/release.yml@refs/heads/main --certificate-oidc-issuer https://token.actions.githubusercontent.com" ] ||
  { echo "cosign stub: $*" >&2; exit 1; }
! grep -q refused "$2.bundle"
STUB
# shellcheck disable=SC2016 # expanded by the stub
printf '#!/bin/sh\necho "$1" >> "$FIXTURES/sleeps"\n' > "${work}/bin/sleep"
chmod +x "${work}/bin/"*

sha256() { if command -v sha256sum > /dev/null; then sha256sum; else shasum -a 256; fi | cut -d ' ' -f 1; }
seconds() { jq -rn --arg t "$1" '$t | fromdate'; }

# fresh NAME starts a case with an empty channel, tik in the list and no release.
fresh() {
  name=$1
  cases=$((cases + 1))
  rm -rf "$FIXTURES" "${work}/out"
  mkdir -p "$FIXTURES/metio/channel" "$FIXTURES/metio/tik" "$FIXTURES/metio/tik-store" "$FIXTURES/metio/breto"
  : > "$FIXTURES/broken"
  : > "$FIXTURES/sleeps"
  : > "$FIXTURES/calls"
  : > "${work}/log"
  echo 'tik SHA256SUMS 2026-12-01T00:00:00Z' > "${work}/list"
  : > "${work}/exclusions"
  page=1
  draft=false prerelease=false
  next_id=$((next_id + 1))
}
next_id=0

# publish REPO TAG PUBLISHED ASSET... adds a release whose assets lie in its
# assets directory.
publish() {
  local repo=$1 tag=$2 published=$3
  shift 3
  next_id=$((next_id + 1))
  jq -cn --argjson id "$next_id" --arg tag "$tag" --arg published "$published" \
    --argjson draft "$draft" --argjson prerelease "$prerelease" \
    '{id: $id, tag_name: $tag, published_at: $published, draft: $draft, prerelease: $prerelease,
      assets: [$ARGS.positional[] | {name: ., state: "uploaded"}]}' --args "$@" \
    >> "$FIXTURES/metio/${repo}/page${page}"
}

# sign REPO TAG ASSET LOGGED INDEX writes an asset and its bundle.
sign() {
  local dir="$FIXTURES/metio/$1/assets/$2"
  mkdir -p "$dir"
  echo "content of $1 $2" > "${dir}/$3"
  jq -n --arg logged "$(seconds "$4")" --arg index "$5" \
    '{mediaType: "application/vnd.dev.sigstore.bundle.v0.3+json",
      verificationMaterial: {tlogEntries: [{logIndex: $index, integratedTime: $logged}]},
      messageSignature: {signature: "good"}}' > "${dir}/$3.bundle"
}

# rewrite REPO TAG ASSET FILTER changes a bundle.
rewrite() {
  local bundle="$FIXTURES/metio/$1/assets/$2/$3.bundle"
  jq "$4" "$bundle" > "${work}/bundle"
  mv "${work}/bundle" "$bundle"
}

# tik TAG LOGGED PUBLISHED INDEX adds a complete release of tik.
tik() {
  sign tik "$1" SHA256SUMS "$2" "$4"
  publish tik "$1" "$3" SHA256SUMS SHA256SUMS.bundle
}

signatures="manifest.mldsa87-p384.sig manifest.slh-dsa-sha2-256s.sig"
# channel TAG SEQUENCE INSTANT publishes a complete manifest without entries.
channel() {
  local dir="$FIXTURES/metio/channel/assets/$1" previous=none
  mkdir -p "$dir"
  if [ "$2" != 1 ]; then previous=$(echo "manifest before $2" | sha256); fi
  printf 'metio-release-manifest 1\nsequence %s\ninstant %s\nprevious %s\n' "$2" "$3" "$previous" > "${dir}/manifest"
  # shellcheck disable=SC2086
  publish channel "$1" "$3" manifest $signatures
}

# run [ARG...] renders at 2026-12-10T12:00:00Z, so the new instant is 11:50.
run() {
  status=0
  PATH="${work}/bin:$PATH" RELEASE_MANIFEST_NOW=$(seconds 2026-12-10T12:00:00Z) \
    "$BASH" "$candidate" --channel metio/channel --repositories "${work}/list" \
    --exclusions "${work}/exclusions" --directory "${work}/out" "$@" > "${work}/log" 2>&1 || status=$?
}

# listed SEQUENCE PREVIOUS PATH... requires success and exactly these entries.
listed() {
  local sequence=$1 previous=$2 path repo tag
  shift 2
  if [ "$status" -ne 0 ]; then fail "exit ${status}, want 0"; return 0; fi
  {
    printf 'metio-release-manifest 1\nsequence %s\ninstant 2026-12-10T11:50:00Z\nprevious %s\n' "$sequence" "$previous"
    for path in "$@"; do
      repo=${path#metio/}; repo=${repo%%/*}
      tag=${path#metio/*/}; tag=${tag%%/*}
      printf '%s  %s\n' "$(echo "content of ${repo} ${tag}" | sha256)" "$path"
    done
  } > "${work}/want"
  if ! cmp -s "${work}/want" "${work}/out/manifest"; then
    fail "another manifest than expected:"
    diff "${work}/want" "${work}/out/manifest" || true
    return 0
  fi
  [ "$(wc -l < "${work}/out/releases.tsv")" -eq $# ] || fail "releases.tsv does not hold $# lines"
  for path in "$@"; do
    [ -f "${work}/out/${path}.bundle" ] || fail "no bundle beside ${path}"
  done
}

# refused WANT_STATUS TEXT... requires that exit status, every text in the
# output, and no manifest.
refused() {
  local want=$1 text
  shift
  if [ "$status" -ne "$want" ]; then fail "exit ${status}, want ${want}"; return 0; fi
  for text in "$@"; do
    grep -qF -- "$text" "${work}/log" || fail "the output lacks: ${text}"
  done
  [ ! -e "${work}/out" ] || fail "a refused run wrote ${work}/out"
}

previous_digest() { sha256 < "$FIXTURES/metio/channel/assets/$1/manifest"; }

fresh "first manifest, in field order"
{
  echo '# the covered repositories'
  echo 'tik-store SHA256SUMS 2026-12-01T00:00:00Z'
  echo 'breto breto_{version}_SHA256SUMS 2026-12-01T00:00:00Z'
  echo 'tik SHA256SUMS 2026-12-01T00:00:00Z'
} > "${work}/list"
tik 1.10 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 11
tik 1.9 2026-12-04T10:00:00Z 2026-12-04T10:00:30Z 12
sign tik-store 1.0 SHA256SUMS 2026-12-05T11:00:00Z 13
publish tik-store 1.0 2026-12-05T11:00:30Z SHA256SUMS SHA256SUMS.bundle
sign breto 3.0 breto_3.0_SHA256SUMS 2026-12-05T12:00:00Z 14
publish breto 3.0 2026-12-05T12:00:30Z breto breto_3.0_SHA256SUMS breto_3.0_SHA256SUMS.bundle
run
listed 1 none metio/breto/3.0/breto_3.0_SHA256SUMS metio/tik/1.10/SHA256SUMS metio/tik/1.9/SHA256SUMS metio/tik-store/1.0/SHA256SUMS
if [ -e "${work}/out/previous" ]; then fail "sequence 1 has a previous file"; fi
[ "$(grep -c '^release download' "$FIXTURES/calls")" -eq 4 ] || fail "a release took more than one download call"
printf 'metio/breto/3.0/breto_3.0_SHA256SUMS\t2026-12-05T12:00:30Z\t2026-12-05T12:00:00Z\t14\t%s\n' \
  "$(echo "content of breto 3.0" | sha256)" > "${work}/want"
head -n 1 "${work}/out/releases.tsv" | cmp -s - "${work}/want" || fail "releases.tsv starts with another line"

fresh "successor"
channel manifest-1 1 2026-12-08T00:00:00Z
tik 1.0 2026-12-07T10:00:00Z 2026-12-07T10:00:30Z 21
tik 1.1 2026-12-09T10:00:00Z 2026-12-09T10:00:30Z 22
run
listed 2 "$(previous_digest manifest-1)" metio/tik/1.1/SHA256SUMS
cmp -s "${work}/out/previous" "$FIXTURES/metio/channel/assets/manifest-1/manifest" || fail "previous is another file"

fresh "no release"
run
listed 1 none

fresh "drafts and prereleases"
draft=true
tik 1.0 2026-12-07T10:00:00Z 2026-12-07T10:00:30Z 21
draft=false prerelease=true
tik 1.1 2026-12-07T10:00:00Z 2026-12-07T10:00:30Z 22
run
listed 1 none

fresh "edges of the window"
channel manifest-1 1 2026-12-08T00:00:00Z
tik at-start 2026-12-07T23:59:50Z 2026-12-08T00:00:00Z 31
tik after-start 2026-12-07T23:59:51Z 2026-12-08T00:00:01Z 32
tik at-end 2026-12-10T11:49:50Z 2026-12-10T11:50:00Z 33
tik after-end 2026-12-10T11:49:51Z 2026-12-10T11:50:01Z 34
run
listed 2 "$(previous_digest manifest-1)" metio/tik/after-start/SHA256SUMS metio/tik/at-end/SHA256SUMS

fresh "a start later than the predecessor"
channel manifest-1 1 2026-12-02T00:00:00Z
echo 'tik SHA256SUMS 2026-12-05T00:00:00Z' > "${work}/list"
tik 1.0 2026-12-04T23:59:50Z 2026-12-05T00:00:00Z 41
tik 1.1 2026-12-04T23:59:51Z 2026-12-05T00:00:01Z 42
run
listed 2 "$(previous_digest manifest-1)" metio/tik/1.1/SHA256SUMS

fresh "a replayed pair under a new tag"
tik 9.9 2026-12-05T10:00:00Z 2026-12-06T13:00:00Z 51
run
refused 1 "metio/tik/9.9/SHA256SUMS: signed 97200 s before its publication"

fresh "a pair published 47 s after signing"
tik 9.9 2026-12-05T10:00:00Z 2026-12-05T10:00:47Z 51
run
listed 1 none metio/tik/9.9/SHA256SUMS

fresh "edges of the span"
tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:10:00Z 52
tik 1.1 2026-12-05T10:01:00Z 2026-12-05T10:00:00Z 53
run
listed 1 none metio/tik/1.0/SHA256SUMS metio/tik/1.1/SHA256SUMS

fresh "outside the span"
tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:10:01Z 52
tik 1.1 2026-12-05T10:01:01Z 2026-12-05T10:00:00Z 53
run
refused 1 "1.0/SHA256SUMS: signed 601 s before" "1.1/SHA256SUMS: signed -61 s before" "2 problems"

entry=.verificationMaterial.tlogEntries
for change in "del(${entry}[0].integratedTime)" "del(${entry}[0].logIndex)" "${entry} += ${entry}" "${entry} = []" \
  "${entry}[0].integratedTime = \"0\"" '. + {base64Signature: "c2ln", cert: "Y2VydA=="}' 'del(.mediaType)'; do
  fresh "bundle changed by ${change}"
  tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 61
  rewrite tik 1.0 SHA256SUMS "$change"
  run
  refused 1 "metio/tik/1.0/SHA256SUMS: the bundle has no single log entry"
done

fresh "one log entry under two tags"
tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 71
tik 1.1 2026-12-05T10:00:00Z 2026-12-05T10:00:40Z 71
run
refused 1 "metio/tik/1.1/SHA256SUMS: shares log entry 71 with metio/tik/1.0/SHA256SUMS"

fresh "every problem in one run"
tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 81
publish tik 1.1 2026-12-05T11:00:00Z SHA256SUMS.bundle
publish tik 1.2 2026-12-05T12:00:00Z SHA256SUMS
tik 1.3 2026-12-05T13:00:00Z 2026-12-05T13:00:30Z 82
rewrite tik 1.3 SHA256SUMS '.messageSignature.signature = "refused"'
publish tik 'v1/4' 2026-12-05T14:00:00Z SHA256SUMS SHA256SUMS.bundle
run
refused 1 "1.1/SHA256SUMS: the release lacks the asset" "1.2/SHA256SUMS: the release lacks the bundle" \
  "1.3/SHA256SUMS: cosign refuses the bundle" "v1/4: the tag cannot stand" "4 problems"

fresh "an unfinished upload"
tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 83
sed 's/"uploaded"/"starter"/' "$FIXTURES/metio/tik/page1" > "${work}/page"
mv "${work}/page" "$FIXTURES/metio/tik/page1"
run
refused 1 "the release lacks the asset"

fresh "an exclusion"
echo 'tik 1.0+x built from the wrong commit' > "${work}/exclusions"
tik 1.0+x 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 91
tik 1a0+x 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 92
tik 1.00x 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 93
rewrite tik 1.0+x SHA256SUMS '.messageSignature.signature = "refused"'
run
listed 1 none metio/tik/1.00x/SHA256SUMS metio/tik/1a0+x/SHA256SUMS
grep -qF 'excluded metio/tik 1.0+x: built from the wrong commit' "${work}/log" || fail "the exclusion went unreported"

fresh "an exclusion of another repository"
echo 'breto 1.0 not this one' > "${work}/exclusions"
publish tik 1.0 2026-12-05T10:00:30Z
run
refused 1 "metio/tik/1.0/SHA256SUMS: the release lacks the asset"

fresh "a gap in the channel"
channel manifest-1 1 2026-12-02T00:00:00Z
channel manifest-3 3 2026-12-04T00:00:00Z
run
refused 1 "metio/channel has no complete release of sequence 2"

fresh "an incomplete release in the channel"
channel manifest-1 1 2026-12-02T00:00:00Z
publish channel manifest-2 2026-12-03T00:00:00Z manifest manifest.mldsa87-p384.sig
publish channel notes 2026-12-03T00:00:00Z
run
listed 2 "$(previous_digest manifest-1)"
grep -qF '::warning::metio/channel manifest-2 lacks' "${work}/log" || fail "the incomplete release went unreported"

fresh "a second tag after a burnt one"
channel manifest-1 1 2026-12-02T00:00:00Z
publish channel manifest-2 2026-12-03T00:00:00Z manifest
channel manifest-2.1 2 2026-12-03T00:00:00Z
run
listed 3 "$(previous_digest manifest-2.1)"

fresh "ten manifests"
for number in 1 2 3 4 5 6 7 8 9 10; do
  channel "manifest-${number}" "$number" "2026-12-0$(((number + 8) / 9))T0$((number % 10)):00:00Z"
done
run
listed 11 "$(previous_digest manifest-10)"

fresh "a repeated sequence"
channel manifest-1 1 2026-12-02T00:00:00Z
channel manifest-1.1 1 2026-12-02T00:00:00Z
run
refused 1 "metio/channel publishes sequence 1 twice"

fresh "a manifest with another sequence than its tag"
channel manifest-1 2 2026-12-02T00:00:00Z
run
refused 1 "the manifest of metio/channel manifest-1 carries another sequence"

fresh "a malformed predecessor"
channel manifest-1 1 2026-12-02T00:00:00Z
echo >> "$FIXTURES/metio/channel/assets/manifest-1/manifest"
run
refused 1 "the manifest of metio/channel manifest-1 is malformed"

fresh "a predecessor younger than the new instant"
channel manifest-1 1 2026-12-10T11:50:00Z
run
refused 1 "is not after the previous manifest's"

fresh "predecessor and release on the second page"
publish channel notes 2026-12-09T00:00:00Z
page=2
channel manifest-1 1 2026-12-02T00:00:00Z
tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 101
run
listed 2 "$(previous_digest manifest-1)" metio/tik/1.0/SHA256SUMS

fresh "a release on both pages"
tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 101
cp "$FIXTURES/metio/tik/page1" "$FIXTURES/metio/tik/page2"
run
listed 1 none metio/tik/1.0/SHA256SUMS

fresh "gh fails twice, then answers"
tik 1.0 2026-12-05T10:00:00Z 2026-12-05T10:00:30Z 111
printf 'x\nx\n' > "$FIXTURES/broken"
run
listed 1 none metio/tik/1.0/SHA256SUMS
[ "$(wc -l < "$FIXTURES/sleeps")" -eq 2 ] || fail "gh was not retried after a pause"

fresh "gh keeps failing"
printf 'x\nx\nx\nx\n' > "$FIXTURES/broken"
run
refused 1 "gh: HTTP 502" "cannot list the releases of metio/channel"
[ "$(wc -l < "$FIXTURES/calls")" -eq 3 ] || fail "gh ran another number of times than 3"

fresh "a repository that does not exist"
echo 'absent SHA256SUMS 2026-12-01T00:00:00Z' > "${work}/list"
run
refused 1 "cannot list the releases of metio/absent"

fresh "a directory that holds a file"
mkdir "${work}/out"
touch "${work}/out/kept"
run
[ "$status" -eq 2 ] || fail "exit ${status}, want 2"
[ "$(ls "${work}/out")" = kept ] || fail "the directory changed"

# malformed LINE TEXT puts LINE after a good one and requires its number.
malformed() {
  fresh "list line: $1"
  { echo 'breto SHA256SUMS 2026-12-01T00:00:00Z'; echo "$1"; } > "${work}/list"
  run
  refused 2 "line 2 $2"
}
malformed 'tik SHA256SUMS' 'is not <repo> <asset> <since>'
malformed 'tik SHA256SUMS 2026-12-01T00:00:00Z more' 'is not <repo> <asset> <since>'
malformed 'metio/tik SHA256SUMS 2026-12-01T00:00:00Z' 'names no repository'
malformed '.. SHA256SUMS 2026-12-01T00:00:00Z' 'names no repository'
malformed 'tik SHA*SUMS 2026-12-01T00:00:00Z' 'names no asset'
malformed 'tik {tag}_SHA256SUMS 2026-12-01T00:00:00Z' 'names no asset'
malformed 'tik SHA256SUMS 2026-12-01' 'has no instant'
malformed 'tik SHA256SUMS 2026-02-30T00:00:00Z' 'has no instant'
malformed 'breto SHA256SUMS 2026-12-02T00:00:00Z' 'lists breto again'

fresh "an empty list"
echo '# nothing' > "${work}/list"
run
refused 2 "lists no repository"

fresh "an exclusion without a reason"
printf '# reasons are required\ntik 1.0\n' > "${work}/exclusions"
run
refused 2 "line 2 is not <repo> <tag> <reason>"

fresh "a settle time of zero"
run --settle 0
refused 2 "--settle takes whole minutes"

echo "bash ${BASH_VERSION}: ${cases} cases, ${failures} failures"
[ "$failures" -eq 0 ]
