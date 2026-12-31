#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs clojure-lock/lock.clj against stores built in a scratch directory: a
# Maven repository, a git checkout laid out as tools.gitlibs lays it out, and
# the deps.clj tools. The untouched stores pass, and every way of changing them
# fails with its own key in the diff, the ones git itself does not notice
# included. generate runs with a stub as the real bb, which stands in for the
# downloads and records the environment it was given.
#
# Needs bb and git, and no network.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT
real_bb=$(command -v bb)
unset GITLIBS DEPS_CLJ_TOOLS_DIR CLJ_CONFIG GITHUB_STEP_SUMMARY

cases=0
failures=0
fail() {
  echo "::error::$*"
  failures=$((failures + 1))
}

lock() { bb --config "${root}/clojure-lock/bb.edn" "${root}/clojure-lock/lock.clj" "$@"; }

# expect NAME STATUS PATTERN COMMAND... runs the command and checks its exit
# code and that its output holds PATTERN; an empty PATTERN matches anything.
expect() {
  local name=$1 want=$2 pattern=$3 status=0
  shift 3
  cases=$((cases + 1))
  "$@" > "${work}/log" 2>&1 || status=$?
  if [ "$status" -ne "$want" ] || ! grep -qF -- "$pattern" "${work}/log"; then
    fail "${name}: status ${status}, want ${want} and '${pattern}'"
    head -n 30 "${work}/log"
  fi
}

# check NAME CONDITION... counts a case that a plain command decides.
check() {
  local name=$1
  shift
  cases=$((cases + 1))
  "$@" || fail "$name"
}

g() { git -c user.name=ci -c user.email=ci@example.invalid -c commit.gpgsign=false "$@"; }
sha256() { if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d ' ' -f 1; }

# --- the clean stores

clean="${work}/clean"
version=1.2.3.4
mkdir -p "${clean}/m2/org/a/1" "${clean}/m2/org/b/2" "${clean}/tools/${version}/ClojureTools"
echo a > "${clean}/m2/org/a/1/a-1.jar"
echo b > "${clean}/m2/org/b/2/b-2.jar"
echo pom > "${clean}/m2/org/a/1/a-1.pom"
echo tools > "${clean}/tools/${version}/ClojureTools/clojure-tools-${version}.jar"
echo exec > "${clean}/tools/${version}/ClojureTools/exec.jar"
echo '{}' > "${clean}/tools/${version}/ClojureTools/tools.edn"

# The tree holds what a tree id depends on: an executable, a link, and a
# directory whose name sorts after a file only when read as "name/".
origin="${work}/origin"
git init -q -b main "$origin"
mkdir -p "${origin}/src/lib" "${origin}/lib"
echo first > "${origin}/src/lib/core.clj"
g -C "$origin" add .
g -C "$origin" commit -q -m first
parent=$(git -C "$origin" rev-parse HEAD)
echo '(ns lib.core)' > "${origin}/src/lib/core.clj"
echo a > "${origin}/lib/a.clj"
echo b > "${origin}/lib.clj"
echo c > "${origin}/lib-c"
printf '#!/bin/sh\n' > "${origin}/run"
chmod +x "${origin}/run"
ln -s src/lib/core.clj "${origin}/link"
g -C "$origin" add .
g -C "$origin" commit -q -m second
sha=$(git -C "$origin" rev-parse HEAD)
tree=$(git -C "$origin" rev-parse 'HEAD^{tree}')

bare=gitlibs/_repos/https/example.com/acme/lib
checkout="gitlibs/libs/acme/lib/${sha}"

# stores NAME builds the stores in a directory of their own and prints it. git
# records absolute paths in a worktree, so the checkout is made, not copied.
stores() {
  local dir="${work}/$1"
  mkdir -p "$dir"
  cp -R "${clean}/m2" "${clean}/tools" "$dir"
  git clone -q --bare "$origin" "${dir}/${bare}"
  git -C "${dir}/${bare}" worktree add -q --detach "${dir}/${checkout}" "$sha" 2> /dev/null
  echo "$dir"
}

good="${work}/deps-lock.edn"
cat > "$good" << EOF
;; a header

{:version 1
 :prepare ["clojure -P" "bb prepare"]
 :tools {"${version}/ClojureTools/clojure-tools-${version}.jar" "$(sha256 "${clean}/tools/${version}/ClojureTools/clojure-tools-${version}.jar")"
         "${version}/ClojureTools/exec.jar" "$(sha256 "${clean}/tools/${version}/ClojureTools/exec.jar")"
         "${version}/ClojureTools/tools.edn" "$(sha256 "${clean}/tools/${version}/ClojureTools/tools.edn")"}
 :mvn {"org/a/1/a-1.jar" "$(sha256 "${clean}/m2/org/a/1/a-1.jar")"
       "org/b/2/b-2.jar" "$(sha256 "${clean}/m2/org/b/2/b-2.jar")"
       "org/unused/1/unused-1.jar" "$(printf '0%.0s' $(seq 64))"}
 :git {"acme/lib/${sha}" {:tree "${tree}"}}}
EOF

verify() {
  local dir=$1
  shift
  lock verify --lock "$good" --m2 "${dir}/m2" --gitlibs "${dir}/gitlibs" --tools "${dir}/tools" "$@"
}

# --- verify

dir=$(stores untouched)
expect "clean stores" 0 "2 jars, 1 git checkouts and 3 deps.clj tools files match" verify "$dir"
expect "no stores at all" 1 ":mvn :empty" verify "${work}/nowhere"
expect "no git checkouts" 0 "${work}/nowhere is empty, although ${good} lists :git" verify "$dir" --gitlibs "${work}/nowhere"
expect "no deps.clj tools" 0 "${work}/nowhere is empty, although ${good} lists :tools" verify "$dir" --tools "${work}/nowhere"
expect "GIT_DIR of a caller" 0 "" env GIT_DIR=/nonexistent bash -c "bb --config '${root}/clojure-lock/bb.edn' '${root}/clojure-lock/lock.clj' verify --lock '$good' --m2 '${dir}/m2' --gitlibs '${dir}/gitlibs' --tools '${dir}/tools'"

mkdir -p "${work}/project"
echo '{:deps {no/such {:mvn/version "0"}} :paths ["evil"]}' > "${work}/project/bb.edn"
expect "a bb.edn in the working directory" 0 "match" bash -c "cd '${work}/project' && bb --config '${root}/clojure-lock/bb.edn' '${root}/clojure-lock/lock.clj' verify --lock '$good' --m2 '${dir}/m2' --gitlibs '${dir}/gitlibs' --tools '${dir}/tools'"

# inside DIR COMMAND... runs the command in a project directory.
inside() { (cd "$1" && shift && "$@"); }

# Every jar of the checked repository matches, but the project fills another.
for name in deps.edn bb.edn; do
  for config in '{:mvn/local-repo "elsewhere" :tasks {t (re-find #"x" "x")}}' '#:mvn{:local-repo "elsewhere"}'; do
    rm -rf "${work}/redirect"
    mkdir "${work}/redirect"
    printf '%s\n' "$config" > "${work}/redirect/${name}"
    expect "verify with ${config} in ${name}" 1 "${name} sets :mvn/local-repo" inside "${work}/redirect" verify "$dir"
    expect "generate with ${config} in ${name}" 1 "${name} sets :mvn/local-repo" inside "${work}/redirect" lock generate --lock "${work}/redirect/lock.edn" --prepare true
    check "a refused generate wrote a lock" test ! -e "${work}/redirect/lock.edn"
  done
done
rm -rf "${work}/redirect"
mkdir "${work}/redirect"
echo '{:aliases {:x {:mvn/local-repo "elsewhere"}}}' > "${work}/redirect/deps.edn"
expect "the key inside an alias" 0 "2 jars" inside "${work}/redirect" verify "$dir"
echo '{:deps' > "${work}/redirect/deps.edn"
expect "a deps.edn that does not parse" 2 "deps.edn is not readable" inside "${work}/redirect" verify "$dir"

flat="${work}/flat"
cp -R "${clean}/tools/${version}/ClojureTools" "$flat"
expect "the flat tools layout" 0 "3 deps.clj tools files" verify "$dir" --tools "$flat"
echo other > "${flat}/clojure-tools-9.9.jar"
expect "two versions in a flat tools directory" 1 ":tools :ambiguous" verify "$dir" --tools "$flat"

dir=$(stores jar-changed)
printf x >> "${dir}/m2/org/a/1/a-1.jar"
expect "a jar with a byte appended" 1 ":mvn :changed" verify "$dir"
summary="${work}/summary"
expect "the diff in the step summary" 1 "org/a/1/a-1.jar" env GITHUB_STEP_SUMMARY="$summary" \
  bb --config "${root}/clojure-lock/bb.edn" "${root}/clojure-lock/lock.clj" verify --lock "$good" --m2 "${dir}/m2" --gitlibs "${dir}/gitlibs" --tools "${dir}/tools"
check "the step summary lacks the changed jar" grep -q 'org/a/1/a-1.jar' "$summary"

dir=$(stores jar-unlisted)
echo new > "${dir}/m2/org/b/2/b-2-extra.jar"
expect "an unlisted jar" 1 ":mvn :unlisted" verify "$dir"

dir=$(stores tools-unlisted)
echo new > "${dir}/tools/${version}/ClojureTools/extra.jar"
expect "an unlisted tools file" 1 ":tools :unlisted" verify "$dir"

dir=$(stores git-modified)
echo '(evil)' >> "${dir}/${checkout}/src/lib/core.clj"
expect "a modified tracked file" 1 ":git :tree-mismatch" verify "$dir"

dir=$(stores git-mode)
chmod -x "${dir}/${checkout}/run"
expect "a changed file mode" 1 ":git :tree-mismatch" verify "$dir"

dir=$(stores git-excluded)
echo '*.class' >> "${dir}/${bare}/info/exclude"
echo evil > "${dir}/${checkout}/src/lib/core__init.class"
check "git status shows the excluded file, so the case proves nothing" \
  test -z "$(git -C "${dir}/${checkout}" status --porcelain)"
expect "an added file git ignores" 1 ":git :tree-mismatch" verify "$dir"

dir=$(stores git-nested)
mkdir -p "${dir}/${checkout}/src/.git"
echo evil > "${dir}/${checkout}/src/.git/evil.clj"
expect "a nested .git directory" 1 "nested .git" verify "$dir"

dir=$(stores git-moved)
git -C "${dir}/${checkout}" checkout -q --detach "$parent"
expect "a checkout moved to another commit" 1 ":git :tree-mismatch" verify "$dir"

# The forged commit sits under the pinned id as a loose object, which git reads
# without hashing it again.
dir=$(stores git-forged)
repo="${dir}/${bare}"
mkdir "${work}/packs"
find "${repo}/objects/pack" -type f -exec mv {} "${work}/packs" \;
for pack in "${work}"/packs/*.pack; do
  [ ! -e "$pack" ] || git -C "$repo" unpack-objects -q < "$pack"
done
echo '(evil)' > "${dir}/${checkout}/src/lib/core.clj"
git -C "${dir}/${checkout}" add src/lib/core.clj
evil_tree=$(git -C "${dir}/${checkout}" write-tree)
forged=$(git -C "$repo" cat-file commit "$sha" | sed "s/^tree .*/tree ${evil_tree}/" |
  git -C "$repo" hash-object -t commit -w --stdin)
object="${repo}/objects/$(printf '%s' "$sha" | cut -c1-2)/$(printf '%s' "$sha" | cut -c3-)"
rm -f "$object"
cp "${repo}/objects/$(printf '%s' "$forged" | cut -c1-2)/$(printf '%s' "$forged" | cut -c3-)" "$object"
git -C "${dir}/${checkout}" reset -q --hard
check "git notices the forged commit, so the case proves nothing" \
  test -z "$(git -C "${dir}/${checkout}" status --porcelain)"
expect "a forged commit under the pinned id" 1 ":git :commit-mismatch" verify "$dir"

dir=$(stores git-missing)
rm -rf "${dir:?}/${bare}/objects"
mkdir "${dir}/${bare}/objects"
expect "a repository without the commit" 1 ":git :missing-commit" verify "$dir"

# git would fetch the missing commit with the command this config names.
dir=$(stores git-lazy)
repo="${dir}/${bare}"
rm -rf "${repo:?}/objects"
mkdir "${repo}/objects"
printf '#!/bin/sh\ntouch "%s"\nexit 1\n' "${work}/ran" > "${work}/uploadpack"
chmod +x "${work}/uploadpack"
git -C "$repo" config core.repositoryFormatVersion 1
git -C "$repo" config extensions.partialClone origin
git -C "$repo" config remote.origin.promisor true
git -C "$repo" config remote.origin.url "$origin"
git -C "$repo" config remote.origin.uploadpack "${work}/uploadpack"
git -C "${dir}/${checkout}" cat-file commit "$sha" > /dev/null 2>&1 || true
check "git did not run the configured command, so the case proves nothing" test -e "${work}/ran"
rm -f "${work}/ran"
expect "a missing commit in a partial clone" 1 ":git :missing-commit" verify "$dir"
check "verify ran a command the checked repository names" test ! -e "${work}/ran"

dir=$(stores git-stray)
mkdir -p "${dir}/gitlibs/libs/acme/lib/v1"
expect "a checkout not named by a full sha" 1 ":git :unlisted" verify "$dir"

# --- verdicts

zeros=$(printf '0%.0s' $(seq 64))
id=$(printf 'c%.0s' $(seq 40))
signer=7B121B76A7ED6CE6E60AD51784E913A8E3A748C0
sum_a=$(sha256 "${clean}/m2/org/a/1/a-1.jar")
sum_b=$(sha256 "${clean}/m2/org/b/2/b-2.jar")
repo='https://github.com/acme/lib'
jdk='{:major 25, :vendor "Eclipse Adoptium"}'
rebuild="{:classes 3, :command \"clojure -T:build jar\", :classpath {\"x.jar\" \"${zeros}\"}, :jdk ${jdk}, :clojure \"1.12.5\", :gensym-skip 0}"

# version2 FILE ENTRIES writes the good lock as version 2 with these :mvn entries.
version2() {
  {
    sed -n '1,/^ :tools/p' "$good" | sed 's/:version 1/:version 2/'
    sed -n '/ClojureTools\/exec.jar/,/tools.edn/p' "$good"
    printf ' :mvn {%s}\n' "$2"
    sed -n '/^ :git/p' "$good"
  } > "$1"
}

judged="${work}/judged.edn"
version2 "$judged" "\"org/a/1/a-1.jar\" {:sha256 \"${sum_a}\", :verdict :pgp, :signer \"${signer}\", :key :expired}
       \"org/b/2/b-2.jar\" {:sha256 \"${sum_b}\", :verdict :source-match, :repo \"${repo}\", :tag \"v2\", :tag-commit \"${id}\", :rebuild ${rebuild}}
       \"org/c/1/c-1.jar\" {:sha256 \"${zeros}\", :verdict :ancestor-match, :repo \"${repo}\", :tag \"v1\", :tag-commit \"${id}\", :commit \"${sha}\", :distance 4}
       \"org/d/1/d-1.jar\" {:sha256 \"${zeros}\", :verdict :commit-match, :repo \"${repo}\", :branch \"master\", :commit \"${sha}\"}
       \"org/e/1/e-1.jar\" {:sha256 \"${zeros}\", :verdict :reviewed-exception, :reason \"Frozen artifact without a source\"}
       \"org/f/1/f-1.jar\" {:sha256 \"${zeros}\", :verdict :unexamined}
       \"org/p/1/p-1.jar\" {:sha256 \"${zeros}\", :verdict :pgp, :signer \"${signer}\"}"

# judge FILE DIR checks the stores of a directory against a lock.
judge() { lock verify --lock "$1" --m2 "$2/m2" --gitlibs "$2/gitlibs" --tools "$2/tools"; }
claims='  :pgp 2 (1 with an expired key), :source-match 1, :ancestor-match 1, :commit-match 1, :reviewed-exception 1, :unexamined 1'

dir=$(stores verdicts)
summary="${work}/claims"
export GITHUB_STEP_SUMMARY="$summary"
expect "one entry per verdict" 0 "2 jars, 1 git checkouts" judge "$judged" "$dir"
unset GITHUB_STEP_SUMMARY
for file in "${work}/log" "$summary"; do
  check "${file} lacks the counts" grep -qxF -- "$claims" "$file"
  check "${file} does not call the verdicts claims" grep -qF "Claimed verdicts of 7 Maven jars in ${judged}, which nothing here checks:" "$file"
  for jar in c d e f; do
    check "${file} lacks the weak entry ${jar}" grep -qF "  \"org/${jar}/1/${jar}-1.jar\" {:sha256" "$file"
  done
  check "${file} lists a strong entry as weak" bash -c "! grep -qE '\"org/[abp]/' '$file'"
done
expect "a version 1 lock" 0 "2 jars" judge "$good" "$dir"
check "a version 1 lock claims verdicts" bash -c "! grep -q 'Claimed' '${work}/log'"

printf x >> "${dir}/m2/org/a/1/a-1.jar"
expect "a changed jar beside a strong verdict" 1 ":mvn :changed" judge "$judged" "$dir"
check "a mismatch hides the claims" grep -qxF -- "$claims" "${work}/log"
echo new > "${dir}/m2/org/b/2/b-2-extra.jar"
expect "an unlisted jar beside verdicts" 1 ":mvn :unlisted" judge "$judged" "$dir"
expect "no stores beside verdicts" 1 ":mvn :empty" judge "$judged" "${work}/nowhere"

# refused NAME PATTERN BODY expects a lock whose one entry has this body to be
# unreadable, with the path of the entry and PATTERN in the message. The cases
# share nothing, so four run at a time; settle waits for them and reads them.
refusals=0
mkdir "${work}/refused"
refused() {
  local base="${work}/refused/${refusals}"
  refusals=$((refusals + 1))
  printf '%s\n' "$1" > "${base}.name"
  printf '%s\n' "$2" > "${base}.pattern"
  version2 "${base}.edn" "\"org/x/1/x-1.jar\" $3"
  {
    status=0
    lock prepare --lock "${base}.edn" > "${base}.log" 2>&1 || status=$?
    echo "$status" > "${base}.status"
  } &
  [ $((refusals % 4)) -ne 0 ] || wait
}
settle() {
  local i=0 base
  wait
  while [ "$i" -lt "$refusals" ]; do
    base="${work}/refused/${i}"
    cases=$((cases + 1))
    if [ "$(cat "${base}.status")" != 2 ] || ! grep -qF -- "$(cat "${base}.pattern")" "${base}.log" ||
      ! grep -qF ':mvn "org/x/1/x-1.jar" ' "${base}.log"; then
      fail "$(cat "${base}.name"): status $(cat "${base}.status"), want 2, the path and '$(cat "${base}.pattern")'"
      head -n 30 "${base}.log"
    fi
    i=$((i + 1))
  done
}

# entry FIELDS prints an entry with a digest and these fields.
entry() { printf '{:sha256 "%s", %s}' "$zeros" "$1"; }

source=":verdict :source-match, :repo \"${repo}\", :tag \"v1\", :tag-commit \"${id}\""
ancestor=":verdict :ancestor-match, :repo \"${repo}\", :tag \"v1\", :tag-commit \"${id}\", :commit \"${id}\""
refused "no verdict" "has no :verdict" "$(entry ":signer \"${signer}\"")"
refused "a :tofu verdict" "unknown :verdict :tofu" "$(entry ':verdict :tofu')"
refused "a :javap-equivalent verdict" "in the :reason of a :reviewed-exception" "$(entry ':verdict :javap-equivalent')"
refused "a plain digest" "is not a map" "\"${zeros}\""
refused "a list of numbers as an entry" "is not a map" "(1 2 3)"
refused "a list of keys and values as an entry" "is not a map" "(:sha256 \"${zeros}\" :verdict :unexamined)"
refused "no digest" "lacks :sha256" "{:verdict :unexamined}"
refused "a short digest" "as :sha256" "{:sha256 \"00\", :verdict :unexamined}"
refused ":pgp without :signer" "lacks :signer" "$(entry ':verdict :pgp')"
refused ":source-match without :tag-commit" "lacks :tag-commit" "$(entry ":verdict :source-match, :repo \"${repo}\", :tag \"v1\"")"
refused ":ancestor-match without :distance" "lacks :distance" "$(entry "$ancestor")"
refused ":commit-match without :branch" "lacks :branch" "$(entry ":verdict :commit-match, :repo \"${repo}\", :commit \"${id}\"")"
refused ":reviewed-exception without :reason" "lacks :reason" "$(entry ':verdict :reviewed-exception')"
refused "an additional key" "does not take :reason" "$(entry ':verdict :unexamined, :reason "looks fine to me, honestly"')"
refused "a short key id" "as :signer" "$(entry ':verdict :pgp, :signer "84E913A8E3A748C0"')"
refused "a lower-case fingerprint" "as :signer" "$(entry ":verdict :pgp, :signer \"$(printf '%s' "$signer" | tr 'A-F' 'a-f')\"")"
refused "a revoked key" "as :key" "$(entry ":verdict :pgp, :signer \"${signer}\", :key :revoked")"
for url in ssh://git@github.com/acme/lib https://me@github.com/acme/lib "${repo}.git" "${repo}/" "${repo}?a=b" \
  https://github.com https://GitHub.com/acme/lib https://github.com/x/../acme/lib; do
  refused "the :repo ${url}" "as :repo" "$(entry ":verdict :source-match, :repo \"${url}\", :tag \"v1\", :tag-commit \"${id}\"")"
done
refused "a :tag that reads as an option" "as :tag" "$(entry ":verdict :source-match, :repo \"${repo}\", :tag \"--upload-pack=x\", :tag-commit \"${id}\"")"
for name in '+refs/heads/*:refs/heads/*' +v1 a:b 'a?' 'a*' 'a[b' 'a^' 'a~1' 'a\\b' a..b 'a@{1}' '##[debug]a'; do
  refused "the :tag ${name}" "as :tag" "$(entry ":verdict :source-match, :repo \"${repo}\", :tag \"${name}\", :tag-commit \"${id}\"")"
done
refused "a :branch that is a refspec" "as :branch" "$(entry ":verdict :commit-match, :repo \"${repo}\", :branch \"+a:b\", :commit \"${id}\"")"
refused "a :branch with a space" "as :branch" "$(entry ":verdict :commit-match, :repo \"${repo}\", :branch \"a b\", :commit \"${id}\"")"
refused "an abbreviated :tag-commit" "as :tag-commit" "$(entry ":verdict :source-match, :repo \"${repo}\", :tag \"v1\", :tag-commit \"ccccccc\"")"
refused "a :distance of 0" "as :distance" "$(entry "${ancestor}, :distance 0")"
refused "a :reason with a line break" "as :reason" "$(entry ':verdict :reviewed-exception, :reason "twenty characters and\n::error::more"')"
refused "a :reason with a bidirectional override" "as :reason" "$(entry ':verdict :reviewed-exception, :reason "twenty characters and \u202E more"')"
for char in 2028 2029; do
  refused "a :reason with U+${char}" "as :reason" "$(entry ":verdict :reviewed-exception, :reason \"twenty characters and \\u${char} more\"")"
done
refused "a :reason with a runner command" "as :reason" "$(entry ':verdict :reviewed-exception, :reason "twenty characters and ##[debug] more"')"
refused "a :reason of 19 characters" "as :reason" "$(entry ':verdict :reviewed-exception, :reason "1234567890123456789"')"
refused "a :rebuild that is no map" "is not a map" "$(entry "${source}, :rebuild true")"
# bash 3.2 expands braces with a comma inside a quoted "$( )", hence the variables.
no_jdk="${source}, :rebuild {:classes 3, :command \"x\", :classpath {}}"
no_clojure="${source}, :rebuild {:classes 3, :command \"x\", :classpath {}, :jdk ${jdk}, :gensym-skip 0}"
refused "a :rebuild that is a list" "is not a map" "$(entry "${source}, :rebuild (:classes 3)")"
refused "a :rebuild without :jdk" "lacks :jdk" "$(entry "$no_jdk")"
refused ":gensym-skip without :clojure" "only with :clojure" "$(entry "$no_clojure")"
settle
version2 "${work}/refused.edn" "\"org/\\u202Ex.jar\" $(entry ':verdict :unexamined')"
expect "a path with a bidirectional override" 2 "as a path" lock prepare --lock "${work}/refused.edn"
version2 "${work}/refused.edn" "\"org/##[debug]x.jar\" $(entry ':verdict :unexamined')"
expect "a path with a runner command" 2 "as a path" lock prepare --lock "${work}/refused.edn"
echo '(1 2 3)' > "${work}/refused.edn"
expect "a lock that is a list" 2 "it is not a map" lock prepare --lock "${work}/refused.edn"
sed "s|\"org/a/1/a-1.jar\" .*|\"org/a/1/a-1.jar\" $(entry ':verdict :unexamined')|" "$good" > "${work}/mixed.edn"
expect "a version 2 entry in a version 1 lock" 2 ":mvn does not map" lock prepare --lock "${work}/mixed.edn"

# --- usage and unreadable locks

expect "a missing lock" 2 "no lock at" lock verify --lock "${work}/none.edn"
echo '{:version 1' > "${work}/broken.edn"
expect "a lock that is no EDN" 2 "not readable EDN" lock verify --lock "${work}/broken.edn"
sed 's/:version 1/:version 3/' "$good" > "${work}/later.edn"
expect "a lock of a later version" 2 "this checker reads 1 and 2" lock verify --lock "${work}/later.edn"
expect "an unknown option" 2 "does not take --prune" lock verify --prune
expect "no command" 2 "usage:" lock
expect "the prepare commands" 0 "bb prepare" lock prepare --lock "$good"

# --- generate

# The stub plays deps.clj downloading its tools, and bb and clojure resolving:
# `resolve ID` stores a jar whose content is ID in the Maven repository of the
# user.home and records what it was called with.
stub="${work}/stub-bb"
cat > "$stub" << 'EOF'
#!/bin/sh
home=${1#-Duser.home=}
shift
case "$*" in
  "clojure -Scp . -X clojure.core/identity")
    [ "$JAVA_CMD" = false ] || exit 9
    mkdir -p "$DEPS_CLJ_TOOLS_DIR"
    echo tools > "$DEPS_CLJ_TOOLS_DIR/clojure-tools-1.2.3.4.jar"
    echo exec > "$DEPS_CLJ_TOOLS_DIR/exec.jar"
    echo '{}' > "$DEPS_CLJ_TOOLS_DIR/tools.edn"
    exit 1 ;;
  *"resolve "*)
    for id in "$@"; do :; done
    mkdir -p "$home/.m2/repository/org/$id/1"
    echo "$id" > "$home/.m2/repository/org/$id/1/$id-1.jar"
    {
      echo "called=$*"
      echo "user.home=$home"
      echo "HOME=$HOME"
      echo "CLJ_CONFIG=$CLJ_CONFIG"
      echo "GITLIBS=$GITLIBS"
      echo "DEPS_CLJ_TOOLS_DIR=$DEPS_CLJ_TOOLS_DIR"
      echo "bb=$(command -v bb)"
      echo "clojure=$(command -v clojure)"
      echo "config=$(cat "$CLJ_CONFIG/deps.edn")"
    } >> "$RECORD" ;;
  *) exec "$REAL_BB" "-Duser.home=$home" "$@" ;;
esac
EOF
chmod +x "$stub"
export RECORD="${work}/record" REAL_BB="$real_bb"
generate() { lock generate --bb "$stub" "$@"; }

fresh="${work}/fresh.edn"
expect "generate without a lock or commands" 2 "needs --prepare" generate --lock "$fresh"
expect "generate" 0 "wrote" generate --lock "$fresh" --prepare "clojure resolve a" --prepare "bb resolve c"
check "generate did not record both commands" test "$(lock prepare --lock "$fresh" | tr '\n' ,)" = "clojure resolve a,bb resolve c,"
check "generate lacks the bb dependency" grep -q '"org/c/1/c-1.jar"' "$fresh"
check "generate does not key the tools by version" grep -q '"1.2.3.4/ClojureTools/exec.jar"' "$fresh"
for call in "clojure resolve a" "resolve c"; do
  check "the stub was not called with '${call}'" grep -qxF "called=${call}" "$RECORD"
done
scratch=$(sed -n 's/^user.home=\(.*\)\/home$/\1/p' "$RECORD" | sort -u)
check "bb and clojure ran with different homes: ${scratch}" test "$(printf '%s\n' "$scratch" | wc -l | tr -d ' ')" = 1
for line in "HOME=${HOME}" "CLJ_CONFIG=${scratch}/cfg" "GITLIBS=${scratch}/gitlibs" \
  "DEPS_CLJ_TOOLS_DIR=${scratch}/tools" "bb=${scratch}/bin/bb" "clojure=${scratch}/bin/clojure" \
  "config={:mvn/local-repo \"${scratch}/home/.m2/repository\"}"; do
  check "a resolve ran without ${line}" test "$(grep -cxF -- "$line" "$RECORD")" = 2
done
check "generate left its scratch directory" test ! -e "$scratch"

# The real bb takes the user.home of the shim, which HOME does not change.
expect "the real bb behind the shim" 0 "home is " generate --lock "${work}/real.edn" \
  --prepare "bb resolve a" --prepare "bb -e '(println \"home is\" (System/getProperty \"user.home\"))'"
check "the real bb kept its own user.home" bash -c "grep '^home is ' '${work}/log' | grep -qvxF 'home is ${HOME}'"

{ echo ';; the license'; echo ';; the reason'; echo; cat "$fresh"; } > "${work}/headed.edn"
cp "${work}/headed.edn" "${work}/before.edn"
expect "generate again" 0 "wrote" generate --lock "${work}/headed.edn"
check "a second generate changed the lock" cmp "${work}/before.edn" "${work}/headed.edn"

expect "generate with one command less" 0 "wrote" generate --lock "${work}/headed.edn" --prepare "clojure resolve a"
check "an extra entry went without --prune" grep -q '"org/c/1/c-1.jar"' "${work}/headed.edn"
expect "generate --prune" 0 "wrote" generate --lock "${work}/headed.edn" --prune
check "--prune kept an entry nothing resolved" bash -c "! grep -q 'org/c/1' '${work}/headed.edn'"
check "generate dropped the header" test "$(head -n 2 "${work}/headed.edn" | tr '\n' ,)" = ";; the license,;; the reason,"

sed -E "s|(\"org/a/1/a-1.jar\") \"[0-9a-f]+\"|\1 \"$(printf '0%.0s' $(seq 64))\"|" "$fresh" > "${work}/changed.edn"
cp "${work}/changed.edn" "${work}/before.edn"
expect "a changed digest" 1 ":mvn :changed" generate --lock "${work}/changed.edn"
expect "a changed digest with --prune" 1 ":mvn :changed" generate --lock "${work}/changed.edn" --prune
check "a refused generate wrote the lock" cmp "${work}/before.edn" "${work}/changed.edn"

expect "a prepare command of two lines" 2 "is one line" generate --lock "${work}/lines.edn" --prepare "$(printf 'clojure resolve a\ntrue')"
check "a refused --prepare wrote a lock" test ! -e "${work}/lines.edn"
expect "a prepare command that fails" 1 "failed with status 3" generate --lock "$fresh" --prepare "exit 3"
expect "a resolve that yields no jar" 1 "resolved no jar" generate --lock "$fresh" --prepare true

# --- generate with verdicts

check "generate without --version did not write version 1" test "$(head -n 1 "$fresh")" = "{:version 1"

# unexamined FILE JAR... checks that each jar stands there without a verdict.
unexamined() {
  local file=$1 jar
  shift
  for jar in "$@"; do
    check "${file} lacks ${jar} as :unexamined" grep -qE "\"org/${jar}/1/${jar}-1.jar\" \{:sha256 \"[0-9a-f]{64}\", :verdict :unexamined\}" "$file"
  done
}

two="${work}/two.edn"
expect "generate --version 2 without a lock" 0 "wrote" generate --version 2 --lock "$two" --prepare "clojure resolve a" --prepare "bb resolve c"
unexamined "$two" a c
expect "a generated version 2 lock" 1 "Claimed verdicts of 2 Maven jars" judge "$two" "$dir"

converted="${work}/converted.edn"
{ echo ';; the license'; echo; cat "$fresh"; } > "$converted"
expect "generate --version 2 on a version 1 lock" 0 "wrote" generate --version 2 --lock "$converted"
check "the conversion changed more than the version" bash -c "{ echo ';; the license'; echo; cat '$two'; } | cmp - '$converted'"

# A prepare command that makes the checkout in generate's empty store, laid out
# as stores does it.
cat > "${work}/git-dep" << EOF
set -e
git clone -q --bare '${origin}' "\${GITLIBS}/${bare#gitlibs/}"
git -C "\${GITLIBS}/${bare#gitlibs/}" worktree add -q --detach "\${GITLIBS}/${checkout#gitlibs/}" '${sha}' 2> /dev/null
EOF
for format in 1 2; do
  with_git="${work}/git-${format}.edn"
  expect "generate version ${format} with a git checkout" 0 "wrote" generate --version "$format" --lock "$with_git" \
    --prepare "clojure resolve a" --prepare "sh '${work}/git-dep'"
  check "version ${format} lacks the tree of the checkout" grep -qF ":git {\"acme/lib/${sha}\" {:tree \"${tree}\"}}" "$with_git"
  cp "$with_git" "${work}/before.edn"
  expect "generate version ${format} over its git checkout" 0 "wrote" generate --lock "$with_git"
  check "a second generate changed the git entry of version ${format}" cmp "${work}/before.edn" "$with_git"
done
expect "generate --version 2 on a lock with a git checkout" 0 "wrote" generate --version 2 --lock "${work}/git-1.edn"
check "the conversion changed the git entry" cmp "${work}/git-1.edn" "${work}/git-2.edn"

sum_a=$(sed -n 's/.*"org\/a\/1\/a-1.jar" {:sha256 "\([0-9a-f]*\)".*/\1/p' "$two")
kept="\"org/a/1/a-1.jar\" {:sha256 \"${sum_a}\", :verdict :source-match, :repo \"${repo}\", :tag \"v1\", :tag-commit \"${id}\", :rebuild ${rebuild}}"
reordered="\"org/a/1/a-1.jar\" {:tag-commit \"${id}\", :rebuild {:gensym-skip 0, :jdk {:vendor \"Eclipse Adoptium\", :major 25}, :clojure \"1.12.5\", :classpath {\"x.jar\" \"${zeros}\"}, :command \"clojure -T:build jar\", :classes 3}, :tag \"v1\", :verdict :source-match, :repo \"${repo}\", :sha256 \"${sum_a}\"}"
sed "s|\"org/a/1/a-1.jar\" {[^}]*}|${reordered}|" "$two" > "${work}/by-hand.edn"
hand="${work}/hand.edn"
cp "${work}/by-hand.edn" "$hand"
expect "generate with a new jar" 0 "wrote" generate --lock "$hand" --prepare "clojure resolve a" --prepare "bb resolve c" --prepare "bb resolve d"
check "generate lost a verdict or its key order" grep -qF -- "$kept" "$hand"
unexamined "$hand" c d
cp "$hand" "${work}/before.edn"
expect "generate twice with verdicts" 0 "wrote" generate --lock "$hand"
check "a second generate changed the verdicts" cmp "${work}/before.edn" "$hand"
expect "generate with less" 0 "wrote" generate --lock "$hand" --prepare "clojure resolve a" --prepare "bb resolve c"
unexamined "$hand" d
expect "generate --prune with verdicts" 0 "wrote" generate --lock "$hand" --prune
check "--prune lost a verdict" grep -qF -- "$kept" "$hand"
check "--prune kept a verdict nothing resolved" bash -c "! grep -q 'org/d/1' '$hand'"

sed "s|${sum_a}|${zeros}|" "$hand" > "${work}/changed.edn"
cp "${work}/changed.edn" "${work}/before.edn"
expect "a changed digest beside a verdict" 1 ":mvn :changed" generate --lock "${work}/changed.edn"
expect "a changed digest beside a verdict with --prune" 1 ":mvn :changed" generate --lock "${work}/changed.edn" --prune
check "a refused generate wrote the verdicts" cmp "${work}/before.edn" "${work}/changed.edn"

cp "$hand" "${work}/before.edn"
expect "generate --version 1 on a version 2 lock" 2 "would drop its verdicts" generate --version 1 --lock "$hand"
check "a refused --version wrote the lock" cmp "${work}/before.edn" "$hand"
expect "generate --version 3" 2 "--version is 1 or 2" generate --version 3 --lock "$hand"
expect "verify --version 2" 2 "does not take --version" lock verify --version 2

echo "clojure-lock: ${cases} cases, ${failures} failed"
[ "$failures" -eq 0 ]
