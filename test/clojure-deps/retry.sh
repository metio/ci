#!/usr/bin/env bash
# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Exercises clojure-deps/resolve.sh with commands that fail like a rate-limited
# tools.deps, against a local server that answers HEAD with HTTP 429 and,
# for a .pom under /wait/, a Retry-After of 5 seconds. Each case checks the outcome and
# how long the script waited, so a retry that stopped honouring Retry-After,
# or that waits although nothing asked for it, fails here.
#
# Needs python3 and curl.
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

cat > "${work}/server.py" << 'EOF'
import http.server, sys
class Handler(http.server.BaseHTTPRequestHandler):
    def do_HEAD(self):
        self.send_response(429)
        if self.path.startswith("/wait/") and self.path.endswith(".pom"):
            self.send_header("Retry-After", "5")
        self.end_headers()
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
EOF
python3 "${work}/server.py" > "${work}/port" &
server_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "${work}/port" ] && break; sleep 0.5; done
port=$(cat "${work}/port")
[ -n "$port" ] || { echo "the 429 server did not start"; exit 1; }

failures=0
fail() {
  echo "FAIL: $1"
  failures=$((failures + 1))
}

# flaky N PATH prints a refusal for PATH and fails until it has run N times.
flaky() {
  printf 'n=$(cat "%s/count-%s" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "%s/count-%s"; ' "$work" "$2" "$work" "$2"
  # The last line quotes the URL as babashka's ex-info message does.
  printf 'if [ "$n" -le %s ]; then echo "Error building classpath. HTTP 429 for http://127.0.0.1:%s%s"; ' "$1" "$port" "$3"
  printf 'echo "{:message \\"HTTP 429 for http://127.0.0.1:%s%s\\", :status 429}"; exit 1; fi; ' "$port" "$3"
  printf 'echo "CLJ_CONFIG=${CLJ_CONFIG:-unset}" > "%s/seen-%s"' "$work" "$2"
}

# run NAME EXPECTED-STATUS ENV... runs resolve.sh and records its seconds.
run() {
  local name=$1 expected=$2 status start
  shift 2
  start=$(date +%s)
  set +e
  env GITHUB_ENV="${work}/env-${name}" GITHUB_OUTPUT="${work}/out-${name}" \
    MIRROR_CONFIG="${work}/mirror-${name}" "$@" bash "$resolve" > "${work}/log-${name}" 2>&1
  status=$?
  set -e
  elapsed=$(($(date +%s) - start))
  [ "$status" = "$expected" ] || fail "${name}: status ${status}, expected ${expected}"
}

# A Retry-After longer than the delay sets the wait.
run retry-after 0 PREPARE="$(flaky 1 a /wait/x.pom)" DELAY=1 MIRROR=
[ "$elapsed" -ge 5 ] || fail "retry-after: waited ${elapsed}s, Retry-After asked for 5"
grep -q 'CLJ_CONFIG=unset' "${work}/seen-a" || fail "retry-after: an empty mirror still set CLJ_CONFIG"

# Without Retry-After the delay alone sets the wait.
run delay 0 PREPARE="$(flaky 1 b /plain/x.pom)" DELAY=1 MIRROR=
[ "$elapsed" -lt 3 ] || fail "delay: waited ${elapsed}s with no Retry-After and a 1s delay"

# max-wait caps a longer Retry-After.
run capped 0 PREPARE="$(flaky 1 c /wait/x.pom)" DELAY=1 MAX_WAIT=1 MIRROR=
[ "$elapsed" -lt 3 ] || fail "capped: waited ${elapsed}s although max-wait is 1s"

# The first failure switches central to the mirror for the rest of the step
# and for the later steps of the job.
run mirror 0 PREPARE="$(flaky 1 d /plain/x.pom)" DELAY=0 MIRROR=https://mirror.example/maven2/
grep -q "CLJ_CONFIG=${work}/mirror-mirror" "${work}/seen-d" || fail "mirror: the retry did not run under CLJ_CONFIG"
grep -q '"central" {:url "https://mirror.example/maven2/"}' "${work}/mirror-mirror/deps.edn" || fail "mirror: deps.edn does not name the mirror"
grep -q "^CLJ_CONFIG=${work}/mirror-mirror$" "${work}/env-mirror" || fail "mirror: CLJ_CONFIG did not reach GITHUB_ENV"
grep -q '^mirror-used=true$' "${work}/out-mirror" || fail "mirror: no mirror-used output"

# Every command runs, in order, and a command reading stdin does not swallow
# the next one.
run order 0 PREPARE="$(printf 'cat > /dev/null; echo one >> %s/order\necho two >> %s/order' "$work" "$work")" DELAY=0 MIRROR=
[ "$(tr '\n' ' ' < "${work}/order")" = "one two " ] || fail "order: ran '$(tr '\n' ' ' < "${work}/order")'"

# A command that keeps failing fails the step after the given attempts.
run exhausted 1 PREPARE="$(flaky 9 e /plain/x.pom)" ATTEMPTS=3 DELAY=0 MIRROR=
[ "$(cat "${work}/count-e")" = 3 ] || fail "exhausted: ran $(cat "${work}/count-e") times, expected 3"
grep -q '::error::' "${work}/log-exhausted" || fail "exhausted: no error annotation"

# A malformed number is refused before anything runs.
run malformed 2 PREPARE="touch ${work}/ran" ATTEMPTS=three MIRROR=
[ ! -e "${work}/ran" ] || fail "malformed: the command ran"

if [ "$failures" -gt 0 ]; then
  echo "${failures} case(s) failed"
  exit 1
fi
echo "every case passed"
