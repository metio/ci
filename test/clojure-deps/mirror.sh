#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Runs clojure-deps/resolve.sh with the real `clojure -P` of the project in
# clojure-deps/testdata against two local servers that answer every request
# with HTTP 429: one stands in for central, the other for MIRROR. After the
# first failure resolve.sh switches central to the mirror, so every request
# of the second attempt must reach the mirror and none may reach central. A
# resolver that keeps asking central after the switch, or that ignores the
# user deps.edn in CLJ_CONFIG, fails here.
#
# Needs clojure and bb on PATH, as breto provides them for clojure-deps/testdata.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
resolve="${root}/clojure-deps/resolve.sh"
work=$(mktemp -d)
server_pid=
cleanup() {
  [ -n "$server_pid" ] && kill "$server_pid" 2> /dev/null
  rm -rf "$work"
}
trap cleanup EXIT

# Both servers append "<name> <method> <path>" to one file, so its order is
# the order of the requests. Retry-After 0 keeps the resolver's own retries
# of a 429 from waiting.
cat > "${work}/server.clj" << 'EOF'
(require '[org.httpkit.server :as server])
(let [[requests ports] *command-line-args*
      lock (Object.)
      start (fn [label]
              (server/run-server
               (fn [{:keys [request-method uri]}]
                 (locking lock
                   (spit requests (str label " " (name request-method) " " uri "\n") :append true))
                 {:status 429 :headers {"Retry-After" "0"}})
               {:port 0 :legacy-return-value? false}))
      central (start "central")
      mirror (start "mirror")]
  (spit ports (str (server/server-port central) " " (server/server-port mirror) "\n"))
  @(promise))
EOF
bb "${work}/server.clj" "${work}/requests" "${work}/ports" &
server_pid=$!
for _ in $(seq 1 40); do [ -s "${work}/ports" ] && break; sleep 0.25; done
read -r central_port mirror_port < "${work}/ports" || { echo "the 429 servers did not start"; exit 1; }

# The servers speak http, which the resolver refuses unless allowed.
export CLOJURE_CLI_ALLOW_HTTP_REPO=1
mkdir -p "${work}/central-config"
printf '{:mvn/repos {"central" {:url "http://127.0.0.1:%s/maven2/"}}}\n' "$central_port" > "${work}/central-config/deps.edn"

set +e
(
  cd "${root}/clojure-deps/testdata"
  env CLJ_CONFIG="${work}/central-config" GITHUB_ENV="${work}/env" GITHUB_OUTPUT="${work}/out" \
    MIRROR="http://127.0.0.1:${mirror_port}/maven2/" MIRROR_CONFIG="${work}/mirror-config" \
    ATTEMPTS=2 DELAY=0 \
    PREPARE="clojure -Sforce -Sdeps '{:mvn/local-repo \"${work}/m2\"}' -P" \
    bash "$resolve"
) > "${work}/log" 2>&1
status=$?
set -e

failures=0
fail() {
  echo "FAIL: $1"
  failures=$((failures + 1))
}

[ "$status" = 1 ] || fail "resolve.sh exited ${status}, expected 1 after two refused attempts"
grep -q '^central get /maven2/' "${work}/requests" || fail "the first attempt did not ask central"
grep -q '^mirror get /maven2/' "${work}/requests" || fail "the attempt after the switch did not ask the mirror"
# Central is asked only before the first request to the mirror.
if awk '$1 == "mirror" { m = 1 } m && $1 == "central" { found = 1 } END { exit !found }' "${work}/requests"; then
  fail "central was asked after the switch to the mirror"
fi
last=$(grep -oE 'HTTP 429 for https?://[^ ",]+' "${work}/log" | tail -n 1)
case "$last" in
  "HTTP 429 for http://127.0.0.1:${mirror_port}/"*) ;;
  *) fail "the last attempt was refused by '${last}', expected the mirror" ;;
esac

if [ "$failures" -gt 0 ]; then
  echo "--- requests"
  cat "${work}/requests" 2> /dev/null
  echo "--- resolve.sh"
  grep -vE '^[[:space:]]+at ' "${work}/log" | cut -c1-300
  echo "${failures} case(s) failed"
  exit 1
fi
echo "every case passed"
