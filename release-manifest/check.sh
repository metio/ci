#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Judges the bytes of a release manifest: its format, its link to the
# predecessor and its freshness. It judges no signature. The README section
# release-manifest states the format.
#
# Usage: check.sh [--previous FILE] (--max-age HOURS | --any-age) MANIFEST
#        check.sh --format-only MANIFEST
#
# --any-age and --format-only serve candidate.sh. Without --previous only a
# manifest of sequence 1 is accepted; --format-only accepts any sequence, since
# it judges neither the link nor the age.
#
# Exits 0 when the manifest is accepted, 1 when it is refused and 2 when the
# call is wrong. RELEASE_MANIFEST_NOW, in epoch seconds, replaces the clock in
# tests. Needs jq, and sha256sum or shasum. Runs under bash 3.2.
set -euo pipefail
export LC_ALL=C

future_tolerance=300

usage() {
  echo "::error::$*" >&2
  echo "Usage: check.sh [--previous FILE] (--max-age HOURS | --any-age) MANIFEST" >&2
  echo "       check.sh --format-only MANIFEST" >&2
  exit 2
}

refuse() {
  printf '::error::%s: %s\n' "$1" "$2" >&2
  exit 1
}

previous='' max_age='' mode='' manifest=''
while [ $# -gt 0 ]; do
  case "$1" in
    --previous | --max-age)
      [ $# -ge 2 ] && [ -n "$2" ] || usage "$1 needs a value"
      if [ "$1" = --previous ]; then
        previous=$2
      else
        [ -z "$mode" ] || usage "$1 excludes --${mode}"
        mode=max-age max_age=$2
      fi
      shift 2
      ;;
    --any-age | --format-only)
      [ -z "$mode" ] || usage "$1 excludes --${mode}"
      mode=${1#--}
      shift
      ;;
    -*) usage "unknown option $1" ;;
    *)
      [ -z "$manifest" ] || usage "more than one manifest"
      manifest=$1
      shift
      ;;
  esac
done
[ -n "$manifest" ] || usage "no manifest"
[ -n "$mode" ] || usage "one of --max-age and --any-age is required"
if [ "$mode" = format-only ] && [ -n "$previous" ]; then usage "--format-only excludes --previous"; fi
if [ "$mode" = max-age ] && ! [[ $max_age =~ ^[1-9][0-9]{0,4}$ ]]; then
  usage "--max-age takes whole hours from 1 to 99999"
fi
for file in "$manifest" ${previous:+"$previous"}; do
  [ -f "$file" ] && [ -r "$file" ] || usage "cannot read ${file}"
done
command -v jq > /dev/null || usage "jq is not on PATH"
now=${RELEASE_MANIFEST_NOW:-$(date -u +%s)}
[[ $now =~ ^[0-9]+$ ]] || usage "RELEASE_MANIFEST_NOW takes epoch seconds"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

sha256() {
  if command -v sha256sum > /dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d ' ' -f 1
}

name='([A-Za-z0-9._+-]+)'
sequence_line='^sequence ([1-9][0-9]{0,8})$'
instant_line='^instant ([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$'
previous_line='^previous (none|[0-9a-f]{64})$'
entry_line="^([0-9a-f]{64})  (metio/${name}/${name}/${name})\$"

# parse FILE refuses FILE unless it follows the format, and leaves its values in
# sequence, instant, epoch, predecessor and entries.
# shellcheck disable=SC2094 # refuse only prints the name of the file being read
parse() {
  local file=$1 line number=0 part misplaced
  sequence='' instant='' epoch='' predecessor='' entries=0
  : > "${work}/paths"
  : > "${work}/lines"
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    case "$number" in
      1)
        [ "$line" = "metio-release-manifest 1" ] ||
          refuse "$file" "line 1 is not metio-release-manifest 1"
        ;;
      2)
        [[ $line =~ $sequence_line ]] || refuse "$file" "line 2 is not a sequence"
        sequence=${BASH_REMATCH[1]}
        ;;
      3)
        [[ $line =~ $instant_line ]] || refuse "$file" "line 3 is not an instant"
        instant=${BASH_REMATCH[1]}
        # An impossible date either fails to convert or comes back as another.
        epoch=$(jq -rn --arg t "$instant" '$t | fromdate | if todate == $t then . else error("no such date") end' \
          2> /dev/null) || refuse "$file" "line 3 is not a real date"
        ;;
      4)
        [[ $line =~ $previous_line ]] || refuse "$file" "line 4 is not a previous digest"
        predecessor=${BASH_REMATCH[1]}
        ;;
      *)
        [[ $line =~ $entry_line ]] || refuse "$file" "line ${number} is not an entry"
        for part in "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}"; do
          case "$part" in . | ..) refuse "$file" "line ${number} names . or .." ;; esac
        done
        printf '%s\n' "${BASH_REMATCH[2]}" >> "${work}/paths"
        printf '%s  %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" >> "${work}/lines"
        entries=$((entries + 1))
        ;;
    esac
  done < "$file"
  [ "$number" -ge 4 ] || refuse "$file" "the header has fewer than 4 lines"

  if [ "$sequence" = 1 ] && [ "$predecessor" != none ]; then
    refuse "$file" "sequence 1 names a previous manifest"
  fi
  if [ "$sequence" != 1 ] && [ "$predecessor" = none ]; then
    refuse "$file" "only sequence 1 has no previous manifest"
  fi

  misplaced=$(awk 'seen[$0]++ { print NR + 4; exit }' "${work}/paths")
  [ -z "$misplaced" ] || refuse "$file" "line ${misplaced} repeats a path"
  # Each part is its own key: whole paths would put metio/tik-store before metio/tik.
  sort -t / -k2,2 -k3,3 -k4,4 "${work}/paths" > "${work}/sorted"
  misplaced=$(awk 'NR == FNR { want[FNR] = $0; next } $0 != want[FNR] { print FNR + 4; exit }' \
    "${work}/sorted" "${work}/paths")
  [ -z "$misplaced" ] || refuse "$file" "line ${misplaced} is out of order"

  # Reading drops a NUL byte and hides a missing final newline.
  {
    printf 'metio-release-manifest 1\nsequence %s\ninstant %s\nprevious %s\n' \
      "$sequence" "$instant" "$predecessor"
    cat "${work}/lines"
  } > "${work}/rendered"
  cmp -s "${work}/rendered" "$file" || refuse "$file" "the bytes differ from the rendered manifest"
}

if [ -n "$previous" ]; then
  parse "$previous"
  want_sequence=$((sequence + 1))
  previous_epoch=$epoch
  want_predecessor=$(sha256 "$previous")
fi
parse "$manifest"

if [ "$mode" != format-only ]; then
  if [ -n "$previous" ]; then
    [ "$sequence" -eq "$want_sequence" ] ||
      refuse "$manifest" "sequence ${sequence} does not follow the previous manifest"
    [ "$predecessor" = "$want_predecessor" ] ||
      refuse "$manifest" "previous is not the digest of the previous manifest"
    [ "$epoch" -gt "$previous_epoch" ] ||
      refuse "$manifest" "the instant is not after the previous manifest's"
  elif [ "$sequence" -ne 1 ]; then
    refuse "$manifest" "sequence ${sequence} needs its previous manifest"
  fi
  [ "$epoch" -le $((now + future_tolerance)) ] || refuse "$manifest" "the instant lies in the future"
  if [ "$mode" = max-age ] && [ $((now - epoch)) -gt $((max_age * 3600)) ]; then
    refuse "$manifest" "the manifest is older than ${max_age} hours"
  fi
fi

echo "sequence ${sequence}, instant ${instant}, ${entries} entries; signatures not judged"
