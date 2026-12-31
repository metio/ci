<!--
SPDX-FileCopyrightText: The ci Authors
SPDX-License-Identifier: 0BSD
-->

# ci

Shared GitHub Actions CI for the `metio` organization: one reusable workflow per
language or build tool, so every project gets the same gates from one place.

## Reusable workflows

| Workflow | For |
|---|---|
| [`baseline.yml`](.github/workflows/baseline.yml) | Every repository — secret scanning with [`leaks`](#leaks), the [DCO](#developer-certificate-of-origin) gate, REUSE compliance, the prose lint of [`harper`](#harper) and the [convention policies](#convention-policies) |
| [`lint.yml`](.github/workflows/lint.yml) | Every project — `breto run ci-lint` (typos, yamllint, actionlint, zizmor, markdownlint) from the caller's `@lint` group |
| [`ci-full.yml`](.github/workflows/ci-full.yml) | Projects whose whole CI fits one job — `breto run ci-full`, the command that runs [everything CI checks](#full-gate) |
| [`golang.yml`](.github/workflows/golang.yml) | Go projects — build, race tests, vet, staticcheck, gosec, gofumpt, govulncheck, and (auto-detected) arch-go and envtest |
| [`clojure.yml`](.github/workflows/clojure.yml) | Clojure projects — test, clj-kondo, eastwood + splint, cljfmt, and clj-watson vulnerabilities, all through `deps.edn` aliases, with the dependencies resolved once per run into a cache that `warm-only: true` saves on `main` |
| [`rust.yml`](.github/workflows/rust.yml) | Rust projects — build and test with the locked dependencies, rustfmt, clippy with warnings as errors, and (with a `deny.toml`) cargo-deny |
| [`hugo.yml`](.github/workflows/hugo.yml) | Hugo websites — build with the caller's `@docs` tools, htmltest when configured, and the deploy from `main` to GitHub Pages or Cloudflare Pages |
| [`maven.yml`](.github/workflows/maven.yml) | Maven (JVM) projects — the POM-driven build plus a javadoc gate, with the local repository cached |
| [`maven-central-release.yml`](.github/workflows/maven-central-release.yml) | Maven Central releases — the change and quota gates, the signed deploy, and the GitHub release |
| [`warm-cache.yml`](.github/workflows/warm-cache.yml) | Every repository whose CI runs only on pull requests — saves the [`breto`](#breto) cache on `main`, where pull request and merge-queue runs can restore it |

More languages/tools follow the same shape.

### Baseline

The checks every repository runs, whatever its language. Each repository calls
the workflow from one job and gates on a second one named `Baseline`, so branch
protection requires the same check everywhere while the jobs behind it change
here:

```yaml
name: Baseline
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
permissions:
  contents: read
jobs:
  checks:
    uses: metio/ci/.github/workflows/baseline.yml@<sha>
  baseline:
    name: Baseline
    needs: [checks]
    if: always()
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - env:
          RESULT: ${{ needs.checks.result }}
        run: '[ "$RESULT" = success ] || { echo "::error::the baseline checks ended in $RESULT"; exit 1; }'
```

It runs [`leaks`](#leaks), `reuse lint`, [`harper`](#harper) and the [convention policies](#convention-policies) on every
push and pull request, and [`dco`](#developer-certificate-of-origin)
on pull requests that a person opened. harper reports its findings as warnings,
which leave the check green, until the metio repositories are free of them.

### Lint

The lint checks every project runs, from the `@lint` group the caller's
`.breto.edn` names. The job runs `breto run ci-lint`, so a local run and CI
check the same things with the same versions:

```yaml
jobs:
  lint:
    name: Lint            # the check reads "Lint / ci-lint"
    uses: metio/ci/.github/workflows/lint.yml@<sha>
```

The Verify aggregate lists the `lint` job like any other. The sole input,
`runs-on`, exists for the rare runner override.

### Full gate

The convention for metio repositories is two breto commands in `.breto.edn`:

- `ci-local` holds what runs before a push: formatting, lint, type and compile
  checks and the fast tests.
- `ci-full` is what CI runs: `ci-local` and everything slower, such as
  integration and end-to-end suites, native builds and fuzz tests. It depends on
  `ci-local`, so CI never skips a check that ran before the push.

```clojure
{:packages ["@babashka" "@lint"]
 :commands {"ci-test" {:run ["bb" "test"]
                       :description "Run the test suite"}
            "ci-local" {:depends ["ci-lint"]
                        :description "What runs before a push"}
            "ci-full" {:depends ["ci-local" "ci-test"]
                       :description "What CI runs"}}}
```

`ci-full.yml` runs `breto run ci-full` in one job, and the Verify aggregate
lists that job like any other:

```yaml
jobs:
  full:
    name: Full            # the check reads "Full / ci-full"
    uses: metio/ci/.github/workflows/ci-full.yml@<sha>
    with:
      clojure-prepare: bb prepare
```

| Input | Default | Meaning |
|---|---|---|
| `runs-on` | `ubuntu-latest` | The runner, Linux or macOS. A platform matrix is a `strategy.matrix` of the calling job that sets this input |
| `timeout-minutes` | `30` | The time limit of the job. A hosted runner ends every job after 360 minutes |
| `clojure-prepare` | empty | Commands that download Clojure dependencies, one per line, which [`clojure-deps`](#clojure-deps) caches and retries. A workflow on `main` that calls `clojure-deps` with the same text saves the cache pull requests restore |

A repository without a `ci-full` command fails the job. The commands find the
job's read-only token in `GH_TOKEN`. The job caches the breto packages and, with
`clojure-prepare`, the Clojure dependencies; cargo, Go and Maven caches exist
only in the workflows of those languages.

**A check moves from `ci-local` to `ci-full`** when its measured duration makes
people wait at every push, or when it needs a service, a container or another
platform than the one in front of them. Measure before moving one: a slow check
that finds most mistakes is worth its time before the push.

**In place of a language workflow or `lint.yml`**, call `ci-full.yml` only when
`ci-full` covers every check that workflow runs, including the ones easily
forgotten: clj-watson in `clojure.yml`, govulncheck in `golang.yml`,
cargo-deny in `rust.yml`. Beside one of them it runs the shared checks twice, so
a repository picks one or the other. [`baseline.yml`](#baseline) stays in every
case.

**Separate jobs** fit better when the checks take long together. breto runs the
commands of `:depends` one after another and stops at the first failure, so one
red run names one failing check and lasts as long as all of them in sum, where
parallel jobs name every failure and last as long as the slowest. Separate jobs
are also the way for checks that need a service container, a secret or Windows,
and for a suite too long for one runner. `ci-full` takes no arguments, so a
repository splits it by giving each part a command and a job of its own that sets
up [`breto`](#breto) and runs that command. Together the jobs run every command
`ci-full` depends on.

### Golang

The Go pipeline is **zero-config**: every job installs the calling repo's
toolchain with the [`breto`](#breto) action from its `.breto.edn`, so CI runs the
exact versions the metio/toolchains groups pin — identical to a local
`breto env` — and a `detect` job skips the architecture gate when there's no
`arch-go.yml`. A controller with envtest-backed tests and a plain library use the
identical call. The repo must ship a `.breto.edn` naming `@go` (see below).

```yaml
# .github/workflows/verify.yml in a Go project
# SPDX-License-Identifier: 0BSD
name: Verify
on:
  pull_request:
    branches: [main]
permissions:
  contents: read
jobs:
  go:
    name: Golang          # checks then read "Golang / test", "Golang / lint", …
    uses: metio/ci/.github/workflows/golang.yml@<sha>

  # … the project's own non-Go jobs (reuse, yaml, docs, container image, dco) …

  verify:
    name: Verify
    needs: [go]            # plus the project's other jobs
    if: always()
    runs-on: ubuntu-latest
    steps:
      - env:
          NEEDS: ${{ toJSON(needs) }}
        run: |
          bad=$(echo "$NEEDS" | jq -r 'to_entries[] | select(.value.result != "success" and .value.result != "skipped") | "\(.key)=\(.value.result)"')
          [ -z "$bad" ] || { echo "::error::$bad"; exit 1; }
```

`@go` provides every tool: `go`, `staticcheck`, `gosec`, `gofumpt`, `govulncheck`,
`arch-go` and `modernize`. A controller adds `@envtest`, which sets
`KUBEBUILDER_ASSETS`, so the envtest suite runs offline against the pinned
Kubernetes; the multi-version envtest
matrix is gone (its coverage lives in the kind smoke gate). The one thing `detect`
still decides: the `architecture` job runs only when an `arch-go.yml` is present;
otherwise it skips cleanly. Four optional inputs cover the variation: `packages`
(default `./...`) limits the test job, for a repository whose generated
acceptance tests run in workflows of their own; `test-timeout-minutes` (default
30) and `lint-timeout-minutes` (default 15) give the test and lint jobs more
time; `tags` passes build tags to every job that
loads packages; `runs-on` exists for the rare runner override.

### Rust

The Rust pipeline installs the calling repo's toolchain with the [`breto`](#breto)
action from its `.breto.edn`, which names `@rust`. `@rust` provides `rustup`,
whose `cargo`, `rustfmt` and `clippy` proxies run the toolchain that
`rust-toolchain.toml` names. The `lint` job fails on any clippy warning; a lint
the project rejects belongs in the `[lints]` table of `Cargo.toml`. A `detect`
job runs the `dependencies` job only when a `deny.toml` exists, and such a repo
also names `cargo-deny` in its `.breto.edn`.

```yaml
# .github/workflows/verify.yml in a Rust project
# SPDX-License-Identifier: 0BSD
name: Verify
on:
  pull_request:
    branches: [main]
permissions:
  contents: read
jobs:
  rust:
    name: Rust            # checks then read "Rust / test", "Rust / lint", …
    uses: metio/ci/.github/workflows/rust.yml@<sha>

  # … the project's own jobs, such as a cross-target build matrix …

  verify:
    name: Verify
    needs: [rust]          # plus the project's other jobs
    if: always()
    runs-on: ubuntu-latest
    steps:
      - env:
          NEEDS: ${{ toJSON(needs) }}
        run: |
          bad=$(echo "$NEEDS" | jq -r 'to_entries[] | select(.value.result != "success" and .value.result != "skipped") | "\(.key)=\(.value.result)"')
          [ -z "$bad" ] || { echo "::error::$bad"; exit 1; }
```

The inputs are `runs-on` and `test-timeout-minutes` (30 by default).

### Clojure

The Clojure pipeline's contract, its jobs and its inputs are described at the
top of [`clojure.yml`](.github/workflows/clojure.yml); its dependency cache is
described under [Warm cache](#warm-cache). A suite that takes too long in one
job runs in parallel shards with `test-shards`:

```yaml
jobs:
  clojure:
    name: Clojure
    uses: metio/ci/.github/workflows/clojure.yml@<sha>
    with:
      test-shards: 4
```

A `test plan` job splits the test namespaces into that many shards, each
`test shard N of M` job runs its namespaces with `clojure -M:test --focus <ns>
…`, and the `test` job passes only when every shard passed, so the check
`Clojure / test` keeps its name. The plan reads the `ns` form of every `.clj`
and `.cljc` file under `test-paths` (default `test`) and takes the namespaces
matching `test-namespace-pattern` (default `-test$`, kaocha's default
`ns-patterns`). It weighs each by its file size and gives the heaviest
remaining one to the lightest shard, so the same files always give the same
shards and a namespace added later joins one without configuration. It fails
when a namespace would be in no shard or in two. A suite whose test runner
looks elsewhere sets the two inputs to match it, and a runner other than
kaocha names its option for one namespace in `test-focus-option` (`-n` for the
Cognitect test runner). kaocha loads every test namespace before it applies
`--focus`, so each shard pays the JVM start and the load of the whole suite on
top of its own tests, and more shards stop paying off once that load
dominates. The default of 1 runs the whole suite in the `test` job.

In a repository with a [`deps-lock.edn`](#clojure-lock), the `lock` job resolves
the lock's commands without any cache and fails when a dependency is missing
from the lock or differs from it, so a dependency bump without its lock update
fails on its pull request. `lock` names another path. Without the file the job
passes with a notice.

### Hugo

The Hugo pipeline installs the calling repo's tools with the [`breto`](#breto)
action from its `.breto.edn`, which names `@docs`, so CI builds with the same
`hugo` and `htmltest` as `breto run` does locally. The `build` job runs an
optional `prepare` command, builds the site in `source`, and checks the result
with htmltest when a config exists: `htmltest-config`, or else the first of
`.htmltest.yml` and `htmltest.yml` in the repository root and then in `source`.
Its `DirectoryPath` is relative to the repository root. The site is deployed
only for a push, a schedule or a manual run on `branch` (`main` by default), to
one of two targets:

- `cname` set: the `deploy` job pushes the site to `gh-pages` with `cname` as
  its domain.
- `cloudflare-project` set: the `deploy-cloudflare` job uploads the site to that
  Cloudflare Pages project with `wrangler pages deploy`, as a deployment of
  `branch` stamped with the commit. It reads the secrets `CLOUDFLARE_API_TOKEN`
  (an API token with the account permission *Cloudflare Pages: Edit*) and
  `CLOUDFLARE_ACCOUNT_ID`, which the caller passes explicitly. Cloudflare
  publishes the upload as production when `branch` is the project's production
  branch.

Without either, nothing is deployed, and a call setting both fails in the
`build` job. Both deploy jobs share one concurrency group, so a repository runs
one deploy at a time. The calling job grants `contents: write`, which the
`deploy` job asks for; `deploy-cloudflare` itself runs with `contents: read`.

```yaml
# .github/workflows/website.yml in a project with a Hugo site in docs/
# SPDX-License-Identifier: 0BSD
name: Website
on:
  push:
    branches: [main]
  pull_request:
    branches: [main]
  schedule:
    - cron: 45 4 * * MON
  workflow_dispatch:
permissions:
  contents: read
jobs:
  website:
    name: Website          # checks then read "Website / build"
    uses: metio/ci/.github/workflows/hugo.yml@<sha>
    permissions:
      contents: write
    with:
      source: docs
      prepare: hack/gen-docs-data.sh
      cname: example.projects.metio.wtf
```

For Cloudflare Pages, the call names the project and passes the two secrets:

```yaml
  website:
    name: Website
    uses: metio/ci/.github/workflows/hugo.yml@<sha>
    permissions:
      contents: write
    with:
      source: docs
      cloudflare-project: example
    secrets:
      CLOUDFLARE_API_TOKEN: ${{ secrets.CLOUDFLARE_API_TOKEN }}
      CLOUDFLARE_ACCOUNT_ID: ${{ secrets.CLOUDFLARE_ACCOUNT_ID }}
```

The inputs are `runs-on`, `source` (`.` by default), `prepare`,
`htmltest-config`, `cname`, `cloudflare-project`, `branch` and
`build-timeout-minutes` (30 by default).

### Maven

The Maven pipeline is **breto-driven and POM-driven**: the JDK and Maven come
from the calling repo's `.breto.edn`, and the gates themselves are the build. A
metio Java project inherits `wtf.metio.maven:maven-parent`, which configures the
static-analysis battery (checkstyle, pmd, spotbugs, dependency analysis, pitest)
into the `verify` lifecycle — so a plugin is added and tuned in the POM, where
Renovate maintains its version, rather than as another tool call in CI.

```yaml
# .github/workflows/verify.yml in a Maven project
# SPDX-License-Identifier: 0BSD
name: Verify
on:
  pull_request:
    branches: [main]
permissions:
  contents: read
jobs:
  maven:
    name: Maven           # checks then read "Maven / build", "Maven / javadoc"
    uses: metio/ci/.github/workflows/maven.yml@<sha>

  # … the project's own non-Maven jobs (reuse, yaml, markdown, dco, policy …) …

  verify:
    name: Verify
    needs: [maven]        # plus the project's other jobs
    if: always()
    runs-on: ubuntu-latest
    steps:
      - env:
          NEEDS: ${{ toJSON(needs) }}
        run: |
          bad=$(echo "$NEEDS" | jq -r 'to_entries[] | select(.value.result != "success" and .value.result != "skipped") | "\(.key)=\(.value.result)"')
          [ -z "$bad" ] || { echo "::error::$bad"; exit 1; }
```

The `build` job runs `mvn verify`; the `javadoc` job compiles the sources and
renders the Javadoc, because the javadoc plugin otherwise runs only in the
`release` profile and a broken doc comment would surface at release time. Both
jobs cache `~/.m2/repository` keyed on the POMs. Four optional inputs cover the
variation: `goals` (default `verify`), `maven-args` (default
`--batch-mode --no-transfer-progress`), `javadoc` (set `false` for a project
with no Java sources), and the shared `runs-on`.

### Maven Central release

`maven-central-release.yml` releases a project inheriting `maven-parent` on its
monthly slot (see [`central-quota`](#central-quota)). The `gate` job asks
[`needs-release`](#needs-release) whether `paths` changed since the last release
and `central-quota` whether the month's budget has room. Only then does the
`tag` job create the release that both gates read, before the `central` job sets
the calendar version, signs and deploys through the `release` profile, so a
deploy is never left without its tag. A deploy that fails outright makes the
`withdraw` job delete the release and its tag again; a cancelled one keeps them,
because its upload may already have reached Central. The `github` job renders
the notes with git-cliff afterwards and attaches them to the release; re-running
it alone is safe.

```yaml
# .github/workflows/release.yml in a Maven project
name: Release
on:
  schedule:
    - cron: 58 20 17 * *    # the repo's slot in krei's release calendar
  workflow_dispatch:
permissions:
  contents: write
concurrency:
  group: ${{ github.workflow }}
  cancel-in-progress: false
jobs:
  release:
    uses: metio/ci/.github/workflows/maven-central-release.yml@<sha>
    with:
      paths: src/main/java pom.xml
    secrets: inherit
```

The caller provides the secrets `MAVEN_CENTRAL_USERNAME`, `MAVEN_CENTRAL_TOKEN`,
`GPG_SECRET_KEY_BASE64` and `GPG_SECRET_KEY_PASSWORD`. `deploy-args` adds
arguments to the deploy, such as `--projects a --also-make` to publish only part
of a reactor.

### Warm cache

A run restores only the caches of its own ref and of the default branch. CI that
runs only on pull requests and in the merge queue therefore saves every cache
under a ref no later run reads, and each run installs its breto packages from
scratch. `warm-cache.yml` runs the [`breto`](#breto) action on `main` for each
setup the caller's CI uses, so the action saves its cache under the key those
jobs compute:

```yaml
# .github/workflows/warm-cache.yml in any project
name: Warm cache
on:
  push:
    branches: [main]
  schedule:
    - cron: 23 4 * * MON   # a new breto release changes the key
  workflow_dispatch:
permissions:
  contents: read
jobs:
  warm:
    name: Warm
    uses: metio/ci/.github/workflows/warm-cache.yml@<sha>
```

`combinations` lists the setups as JSON, one object per runner and project:
`runs-on`, `project` (default `.`), `registries` (default
`github:metio/toolchains`), and `repository` with `path` for a project the CI
job checks out from another repository. The default warms `ubuntu-latest` with
the repository's own `.breto.edn`, which is what `lint.yml`, `ci-full.yml`,
`rust.yml` and the other pipelines here set up. A setup that differs from the CI job's in any of
these warms a key no run looks up. The caches of the language pipelines
(cargo, Go modules, Maven) are keyed inside those workflows and stay cold on
pull requests unless the caller's CI also runs on `main`.

`clojure.yml` resolves the dependencies of every alias it runs in its
`dependencies` job, retrying when Maven Central answers with an error, and
saves them as one cache keyed on the `deps.edn` files. The other jobs restore
that cache and download nothing. Called with `warm-only: true`, it runs only
the `dependencies` job, so a job in the same warm-cache workflow saves the
cache on `main` and pull request and merge-queue runs restore it. Jobs outside
`clojure.yml` restore and warm their own cache with the
[`clojure-deps`](#clojure-deps) action. Add `deps.edn` to the `paths` filter if
the workflow has one:

```yaml
jobs:
  warm:
    name: Warm
    uses: metio/ci/.github/workflows/warm-cache.yml@<sha>
  clojure:
    name: Clojure
    uses: metio/ci/.github/workflows/clojure.yml@<sha>
    with:
      warm-only: true
```

## Actions

Composite actions for release pipelines — call them directly from a repo's
release workflow.

### `breto`

Installs [breto](https://github.com/metio/breto) from its signed release, installs
the packages of the project's `.breto.edn` and puts the project's tools and
variables on `PATH` and in the environment of the later steps:

```yaml
- uses: actions/checkout@<sha>
- uses: metio/ci/breto@<sha>
  with:
    registries: github:metio/toolchains
- run: breto run ci-lint
```

`version` picks the breto release (default `latest`), `project` the directory
holding the `.breto.edn` (default `.`), and `cache: false` skips the Actions cache
of installed packages. `packages` installs the packages it lists, separated by
spaces, in place of the project's `.breto.edn`. `registries` adds registries after
breto's default metio/packages, one per line: a directory in the workspace,
`github:OWNER/REPO` or `gitlab:gitlab.com/GROUP/PROJECT` for a registry published as
signed releases, or a breto registry map for other hosts and signers:

```yaml
    registries: |
      github:metio/toolchains
      {:forgejo "codeberg.org/OWNER/REPO" :signature false}
```

The cache key names the platform, the breto release, the configuration with the
project's `.breto.edn` and the files of local registries, and the release each
published registry resolves to. The action restores the newest cache of the same
configuration, then runs `breto update` on the published registries, so a
restored cache never decides which registry release is active, and keys the cache
on the releases that update activated. It saves the cache after `breto env` only
when that key differs from the one it restored, so a registry that moves a
package to a new version produces one new cache, which later runs restore
exactly.

### `clojure-deps`

Restores the Clojure dependency cache, runs the commands that download what the
job needs, and saves the cache, for a job that runs `clojure` or `bb` outside
[`clojure.yml`](#reusable-workflows): a release that runs the tests, a native
build, a babashka test suite. The commands run with the tools of a
[`breto`](#breto) step on `PATH`, one per line, each until it succeeds:

```yaml
- uses: metio/ci/breto@<sha>
  with:
    registries: github:metio/toolchains
- uses: metio/ci/clojure-deps@<sha>
  with:
    prepare: |
      clojure -P
      clojure -P -T:build
- run: sh dev/build-native.sh
```

A babashka project prepares with `bb prepare`, which downloads the `:deps` of
`bb.edn`. The key names the runner's OS, the `deps.edn` and `bb.edn` files of the
workspace and the commands, so jobs preparing different aliases keep separate
caches. When that key is missing, the action restores the newest cache with the
same `key-prefix` (default `clojure-deps`, which `clojure.yml` saves under too)
and the commands download only what it lacks. It saves the cache on every ref
whose key missed (`save: false` turns that off). A run reads only the caches of
its own ref and of the default branch, so a workflow on `main` that calls the
action, such as the release workflow or a warm-cache workflow, is what pull
request and merge-queue runs restore.

Maven Central answers bursts from the shared runner addresses with HTTP 429. A
failed command runs again up to `attempts` times in all (default 4), after
`delay` seconds (default 15), doubling each time, or after the `Retry-After` the
refusing host names when that is longer, never longer than `max-wait` (default
120). After the first failure central comes from `mirror` (default Google's
mirror of Maven Central, `https://maven-central.storage-download.googleapis.com/maven2/`)
through a user `deps.edn` under `CLJ_CONFIG`, which the action also exports to
the later steps of the job; `mirror: ""` keeps central. Outputs: `cache-hit`,
`key` and `mirror-used`.

`cache: "false"` neither restores nor saves the cache, and `lock` checks
everything the commands downloaded against a [`clojure-lock`](#clojure-lock)
file. A release sets both.

### `clojure-lock`

Fails unless every dependency on the runner matches a lock file committed to the
repository. A git sha or a version in `deps.edn` does not guarantee that by
itself: a cache any workflow on the default branch may write can hold other
files, tools.gitlibs uses an existing checkout without looking at it, and Maven
artifacts come with checksums from the server that serves them. A release
therefore restores no cache and compares what it downloaded with the lock:

```yaml
# .github/workflows/release.yml in a Clojure project
cache-mode: none

jobs:
  release:
    steps:
      - uses: actions/checkout@<sha>
        with:
          persist-credentials: false
      - uses: metio/ci/breto@<sha>
        with:
          registries: github:metio/toolchains
          cache: "false"
      - uses: metio/ci/clojure-deps@<sha>
        with:
          cache: "false"
          lock: deps-lock.edn
      - run: clojure -T:build uber
      - uses: metio/ci/clojure-lock@<sha>
      - uses: metio/ci/container-release@<sha>
        with:
          image: ghcr.io/metio/tool
          version: ${{ steps.version.outputs.version }}
          build-cache: "false"
```

`clojure-deps` checks the deps.clj tools before anything can start them, runs the
commands the lock names and checks the result. `clojure-lock` goes after the last
build step and before the first step that signs or publishes, and catches what a
build step downloaded on its own. A job that resolves without `clojure-deps`,
such as a native build on another runner, runs it as well. Its inputs are `lock`
(default `deps-lock.edn`) and `working-directory`.

actionlint 1.7.12 does not know `cache-mode`. This `.github/actionlint.yaml`
silences that message alone:

```yaml
paths:
  .github/workflows/**/*.{yml,yaml}:
    ignore:
      - 'unexpected key "cache-mode" for "(workflow|job)" section'
```

#### Writing the lock

`generate` runs the commands a release needs against empty dependency stores,
whatever the machine already holds, and writes what they downloaded. It runs from
a checkout of this repository, in the directory of the project:

```shell
lock() { bb --config ../ci/clojure-lock/bb.edn ../ci/clojure-lock/lock.clj "$@"; }
lock generate --prepare 'clojure -P -T:build' --prepare 'clojure -P -M:native'
```

The lock records the commands, so later runs need only `lock generate`. New
dependencies are added and old entries stay, which is harmless; `--prune` drops
the entries nothing resolved. A digest that changed for the same version is
refused, because that is what an attack looks like. Comment lines at the start of
the file survive, so the license header goes there. `lock verify` checks the
stores of the machine, and `lock prepare` prints the commands.

The file is EDN with one entry per line. This is version 1 of the format; version
2 adds a [verdict](#verdicts) to every Maven jar:

```clojure
{:version 1
 :prepare ["clojure -P -T:build"]
 :tools {"1.12.6.1673/ClojureTools/exec.jar" "<sha-256>"}
 :mvn {"org/clojure/clojure/1.12.5/clojure-1.12.5.jar" "<sha-256>"}
 :git {"io.github.metio/briko/<commit>" {:tree "<git tree id>"}}}
```

`:mvn` lists every jar of the Maven repository, `:tools` every file of the
deps.clj tools, and `:git` every checkout of a git dependency. For a checkout the
check hashes the commit and all files on disk itself, ignored ones included,
since git's own answers come from the same directory. Poms are not listed: they
decide only which jars resolve, and each of those has to be in the lock.

The check reads the default Maven repository. It fails when that holds no jar
although the lock lists some, and when `deps.edn` or `bb.edn` sets
`:mvn/local-repo` at its top level, because the jars would be somewhere else. It
does not see a command that moves the repository itself, with `-Sdeps`, a
`deps.edn` under `CLJ_CONFIG` or one in a subdirectory, so look for those when
reviewing a workflow or the `:prepare` commands.

babashka decides which deps.clj tools and which Clojure a project gets by
default, so a new babashka would fail the check in an unrelated pull request. Two
pins prevent that: `org.clojure/clojure` with its version in the `:deps` of
`deps.edn`, and of `bb.edn` if that has dependencies, and the tools version in
`.breto.edn`:

```clojure
{:packages ["@jdk25" "@clojure"]
 :env {"DEPS_CLJ_TOOLS_VERSION" "1.12.6.1673"}}
```

A job that gives `breto` its `packages` directly does not read that file and sets
the variable in its `env`.

Three kinds of git dependency cannot be locked, because their checkouts differ
from their commits: one with `:deps/prep-lib`, which compiles into the checkout,
one whose `.gitattributes` rewrite files on checkout, and one with a submodule.
The check fails for all three.

#### Verdicts

A digest says which jar is expected, and a verdict why that jar is trusted. In
version 2 of the lock every entry of `:mvn` is a map with the digest, one verdict
and the evidence for it. `:prepare`, `:tools` and `:git` are the same as in
version 1:

```clojure
{:version 2
 :prepare ["clojure -P -T:build"]
 :tools {"1.12.6.1673/ClojureTools/exec.jar" "<sha-256>"}
 :mvn {"org/a/1/a-1.jar" {:sha256 "<sha-256>", :verdict :pgp, :signer "7B121B76A7ED6CE6E60AD51784E913A8E3A748C0"}
       "org/b/1/b-1.jar" {:sha256 "<sha-256>", :verdict :source-match, :repo "https://github.com/fipp/fipp", :tag "v0.6.29", :tag-commit "<commit>"}
       "org/c/1/c-1.jar" {:sha256 "<sha-256>", :verdict :ancestor-match, :repo "https://github.com/yogthos/Selmer", :tag "v1.13.5", :tag-commit "<commit>", :commit "<commit>", :distance 4}
       "org/d/1/d-1.jar" {:sha256 "<sha-256>", :verdict :commit-match, :repo "https://github.com/clj-commons/potemkin", :branch "master", :commit "<commit>"}
       "org/e/1/e-1.jar" {:sha256 "<sha-256>", :verdict :reviewed-exception, :reason "Frozen artifact of 2009, unsigned, no source in the jar"}
       "org/f/1/f-1.jar" {:sha256 "<sha-256>", :verdict :unexamined}}
 :git {}}
```

| Verdict | Claim | Required | Optional |
| --- | --- | --- | --- |
| `:pgp` | the published signature is valid for this key | `:signer` | `:key :expired` |
| `:source-match` | every non-generated entry and every class equals the tag's tree or its rebuild | `:repo`, `:tag`, `:tag-commit` | `:rebuild` |
| `:ancestor-match` | the same, at an older commit the tag reaches | `:repo`, `:tag`, `:tag-commit`, `:commit`, `:distance` | `:rebuild` |
| `:commit-match` | the same, at a commit on a branch, without a version tag | `:repo`, `:branch`, `:commit` | `:rebuild` |
| `:reviewed-exception` | a person accepted the jar for the stated reason | `:reason` | |
| `:unexamined` | none, nobody has looked yet | | |

`:pgp` and `:source-match` are strong, the other four weak. A lock with an unknown
verdict, or with a missing, malformed or additional key, is unreadable and fails:

- `:signer` is the whole fingerprint of the primary key in upper case, which stays
  the same when a signing subkey changes. `:key :expired` notes a valid signature
  whose key has expired. A jar signed with a revoked key is a
  `:reviewed-exception`.
- `:repo` is an https URL with a lower-case host and without user name, query,
  trailing slash, `.git` or a `.` or `..` segment.
- `:tag` and `:branch` are plain names, never an option, refspec, range or pattern
  of git.
- No text holds control or bidirectional characters, or `##[`, which a GitHub
  runner reads as a command. The same goes for the path of a jar.
- `:tag-commit` and `:commit` are whole commit ids, and `:tag-commit` is the commit
  a tag points at, not the tag object.
- `:distance` is what `git rev-list --count <commit>..<tag-commit>` prints.
- `:reason` is one line of at least 20 characters. Two jars whose bytecode only
  `javap` finds equal do not match; a `:reason` may say so.
- `:rebuild` tells how the classes of a jar were compiled for the comparison. It
  belongs into the entry of every jar with classes. The lock does not show which
  jars those are, so whoever repeats the comparison has to insist on it:

```clojure
{:classes 12
 :command "clojure -T:build jar"
 :classpath {"org/clojure/clojure/1.12.5/clojure-1.12.5.jar" "<sha-256>"}
 :jdk {:major 25, :vendor "Eclipse Adoptium"}
 :clojure "1.12.5" ; for Clojure code compiled ahead of time
 :gensym-skip 0}    ; only with :clojure
```

`lock generate --version 2` starts a lock in this format or converts one of
version 1. A jar without a verdict becomes `:unexamined`, and so does every new jar
of a later `lock generate`, which keeps the version and the existing verdicts. It
refuses `--version 1` for a version 2 lock. Before a repository moves to version 2,
every `metio/ci` pin in it has to be at a release that reads it, since an older
check fails on the file.

The check prints how many jars claim each verdict and lists the weak entries, in
the log and in the step summary. Verdicts never change whether it passes, and they
have these limits:

1. A verdict is a claim of whoever wrote the lock, and nothing here checks it. A
   false `:pgp` or `:source-match` passes and is not in the list of weak entries.
2. A strong verdict is only as good as its root. An author can name their own key
   or their own fork, so it stands without the maintainer only when its `:signer`
   or `:repo` was accepted for that Maven group before.
3. An edit by hand can put a new digest beside an old verdict. `generate` refuses a
   changed digest, the format cannot.
4. An edit by hand back to version 1 drops all verdicts and passes.
5. No process clears weak entries yet, so this makes them visible and gates
   nothing. Such a process has to compare the lock with the one on the base branch
   and ask the maintainer about every weak entry that is new or whose digest or
   evidence changed, every `:signer` or `:repo` that is new for a group, every
   entry rewritten under the same path, and every jar of a version 1 lock, as weak.

### `babashka-executable`

Turns an uberjar into self-contained executables for Linux and macOS on amd64 and
arm64, by prepending the babashka binary of each platform to it. A babashka
executable carries no JVM, so it suits programs that babashka can run as they are;
programs that load Java libraries need a native image or a JVM instead. It uses the
version of `bb` on `PATH`, so install that first with [`breto`](#breto).

```yaml
- run: bb uberjar target/tool.jar -m tool.main
- id: executable
  uses: metio/ci/babashka-executable@<sha>
  with:
    name: tool
    jar: target/tool.jar
    version: ${{ steps.version.outputs.version }}
- uses: metio/ci/cosign-sign-blob@<sha>
  with:
    file: ${{ steps.executable.outputs.checksums }}
- run: gh release create "$VERSION" dist/*
```

### `leaks`

Scans the commits a change adds for secrets with
[betterleaks](https://github.com/betterleaks/betterleaks): the base..head range
of a pull request or a merge group, the before..after range of a push, and the
whole history on any other event. The job checks the repository out with `fetch-depth: 0`:

```yaml
- uses: actions/checkout@<sha>
  with:
    fetch-depth: 0
    persist-credentials: false
- uses: metio/ci/leaks@<sha>
```

Findings are redacted from the log. A finding that is no secret, such as a test
fixture, goes into `.betterleaksignore` at the repository root as the fingerprint
betterleaks prints for it. `range` takes git log options in place of the range
the event implies, such as `--all`, and `path` names another repository in the
workspace to scan.

### `harper`

Lints the prose of the Markdown files a repository tracks with
[harper](https://github.com/Automattic/harper). It reads `docs` and `kb`, or the
whole tree when neither exists, and skips the files git marks
`linguist-generated` in `.gitattributes`, since generated prose is fixed where
it is generated. Every finding becomes an annotation on its line:

```yaml
- uses: actions/checkout@<sha>
  with:
    persist-credentials: false
- uses: metio/ci/harper@<sha>
```

Spell checking and title case are off, and so are the rules that mostly
misfire on code spans, list items and tool names: SentenceCapitalization,
SplitWords, OrthographicConsistency, ExpandConfiguration, CompoundNouns,
MassNouns and Everyone. `ignore` skips further rules, `paths` names what to lint
in place of `docs` and `kb`, and `fail: false` turns findings into warnings
that leave the step green. `harper/harper.sh` runs the same lint outside a
workflow, and the `ci-harper` command of metio/toolchains runs the same rules
locally.

### `calver`

The org's single version calculator (see [Versioning](#versioning)). Named for
the scheme so another scheme could be added alongside it later:

```yaml
- id: version
  uses: metio/ci/calver@<sha>
  # with: { prefix: v }       # "v" prefix for the default shape (e.g. Terraform-provider tags)
  # with: { library: true }   # imported Go module → v1.YYYYMMDD.SSSSS
- run: echo "${{ steps.version.outputs.version }}"   # 2026.6.20143022, or v1.20260620.52222 in library mode
```

### `detect-repo-type`

Classifies the repo and emits `library` (true for an imported Go library — a Go
module with no `package main`), which you pass straight to `calver`. So a release
workflow is one shape for every repo:

```yaml
- id: kind
  uses: metio/ci/detect-repo-type@<sha>
- id: version
  uses: metio/ci/calver@<sha>
  with:
    library: ${{ steps.kind.outputs.library }}
```

### `needs-release`

Decides whether a release is warranted — `true` on a first release (no prior
tag) or when commits since the last release touched the given paths, so a
scheduled run no-ops on a quiet period. Needs a full-history checkout:

```yaml
- uses: actions/checkout@<sha>
  with:
    fetch-depth: 0
- id: gate
  uses: metio/ci/needs-release@<sha>
  with:
    paths: go.mod main.go internal api Dockerfile
- if: steps.gate.outputs.needed == 'true'
  run: echo "releasing ${{ steps.gate.outputs.last }} → next"
```

Each entry of `paths` is a git pathspec and reaches git unexpanded, so a pattern
such as `*.edn` also matches a file deleted since the last release: a push that
only removes a matching file still warrants a release.

In a monorepo releasing several units with prefixed tags (`myapp-2026.7.1…`),
scope the boundary to one unit's tags with `tag-match` — otherwise another
unit's newer tag hides this unit's pending changes:

```yaml
- id: gate
  uses: metio/ci/needs-release@<sha>
  with:
    paths: units/myapp
    tag-match: myapp-*
```

### `release-notes`

Installs git-cliff and renders release notes for a version using the org-wide
git-cliff config, writing them to a file for `gh release create --notes-file`:

```yaml
- id: notes
  uses: metio/ci/release-notes@<sha>
  with:
    version: ${{ steps.version.outputs.version }}
    previous: ${{ steps.gate.outputs.last }}   # empty on the first release
- run: gh release create "$VERSION" --notes-file "${{ steps.notes.outputs.file }}"
```

The git-cliff version and the config pin live in the action (Renovate bumps
both), so consumers just bump the action ref — no per-repo git-cliff wiring. This
repo's own `release.yml` uses it.

For one unit of a monorepo, scope the notes to the unit's files
(`include-paths`) and its tag lineage (`tag-pattern`) so another unit's
commits and tags never leak into this unit's changelog:

```yaml
- id: notes
  uses: metio/ci/release-notes@<sha>
  with:
    version: myapp-${{ steps.version.outputs.version }}
    previous: ${{ steps.gate.outputs.last }}
    include-paths: units/myapp/**
    tag-pattern: ^myapp-
```

#### Serialize release runs (required)

A release's notes cover the range since the previous tag, and that lower bound is
read (via [`needs-release`](#needs-release)) when the run starts — before the run
creates its own tag. Two merges in quick succession would each read the bound
before either has tagged, so both releases get nearly identical, overlapping
notes. `concurrency` is a per-workflow key, so it can't live in these actions —
**every release workflow that uses `release-notes` must add it itself:**

```yaml
# top level in release.yml, alongside `on:` / `permissions:`
concurrency:
  group: ${{ github.workflow }}
  cancel-in-progress: false
```

Queueing (never cancelling the in-flight run) lets the earlier release finish and
tag first, so the next run reads that tag and its notes start there. Moving the
notes step later does not fix this — if two runs' release jobs interleave, the
later-triggered one can still tag first and overlap; serializing the runs is what
guarantees ordering. Trade-off: with `cancel-in-progress: false`, three merges
inside one run's duration keep only the newest queued run (GitHub cancels the
middle one), so that one calendar version is skipped — no commits are lost from
the changelog, there's just no separate release for it.

### `central-quota`

Maven Central meters publishing **per organization**: 7 releases a calendar
month on the free tier, averaged over a rolling three-month window (plus 1,167
files and 78 MB). That budget is shared by every metio repo publishing under the
`wtf.metio` namespace, so no single repo's workflow can tell whether one more
release fits. This action counts what the Central-publishing repos already
released this month and answers that question:

```yaml
- id: quota
  uses: metio/ci/central-quota@<sha>
- if: steps.gate.outputs.needed == 'true' && steps.quota.outputs.available == 'true'
  run: mvn deploy
```

The canonical repo list lives in the action's `repos` default — add a repo there
when it starts publishing, and every caller picks it up on the next pin bump.
Skipping costs nothing: [`needs-release`](#needs-release) measures against the
last *release*, not the last run, so a repo passed over in a full month still
sees its changes at its next slot.

#### The Maven release rhythm

Central-publishing repos do **not** release per merge. Each runs a monthly
scheduled workflow on its own day-of-month slot, gated on
[`needs-release`](#needs-release) (did anything change?) and `central-quota`
(is there budget?). [krei](https://github.com/metio/krei) writes these workflows
and plans the slots from each repo's `:release` cadence: a hash of the repo id
picks the day, a taken day passes on to the next free one, and `:after` places a
repo after the ones it builds on, so a downstream repo's own slot already sees
the new parent. Staggering the slots spreads the deployments through the month
instead of bursting them. Each `release.yml` carries its slot in its cron line.

Seven slots fit a budget of seven, and in a typical month most repos have no
changes and skip themselves. The quota guard holds the line when manual
`workflow_dispatch` runs push a month past the limit. The limit is a three-month average, so an
occasional busy month (a security fix, a coordinated bump) is expected to be fine.

A repo earns a slot by deploying to Central from its release workflow, which is
not the same as having a `pom.xml`: `ilo` is a Maven project that ships native
binaries on its GitHub release.

This applies only to Maven Central. GitHub releases, container images, and Go
modules are unmetered, so those repos keep releasing on every qualifying push.

### `cosign-sign-blob`

Installs cosign and keyless-signs a file, writing `<file>.bundle` (e.g. the
checksums). Needs `permissions: { id-token: write }`:

```yaml
- uses: metio/ci/cosign-sign-blob@<sha>
  with:
    file: dist/SHA256SUMS
```

### `release-manifest`

Renders and checks the release manifest: one file that names the checksum file
of every release of the covered repositories, numbered and chained to its
predecessor. A reader holding the newest manifest can tell a release that was
withdrawn, replaced or never published from one it merely failed to see. The
action holds no key, signs nothing, publishes nothing and judges no signature
of a manifest.

`candidate` renders the next unsigned manifest. One repository, the channel,
calls it from a workflow of its own; release workflows stay as they are:

```yaml
# .github/workflows/candidate.yml in the channel repository
# SPDX-License-Identifier: 0BSD
name: Candidate
on:
  schedule:
    - cron: "17 5 * * *"
  workflow_dispatch:
permissions:
  contents: read
jobs:
  candidate:
    runs-on: ubuntu-latest
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@<sha>
        with:
          persist-credentials: false
      - uses: metio/ci/breto@<sha>
        with:
          packages: jq
      - id: candidate
        uses: metio/ci/release-manifest@<sha>
        with:
          command: candidate
          repositories: repositories.txt
          exclusions: exclusions.txt # optional
      - uses: actions/upload-artifact@<sha>
        with:
          name: candidate-${{ steps.candidate.outputs.sequence }}
          path: ${{ steps.candidate.outputs.directory }}
```

`check` judges the format of a manifest, its link to the predecessor and its
age:

```yaml
- uses: metio/ci/release-manifest@<sha>
  with:
    command: check
    manifest: manifest
    previous: previous # required unless the manifest has sequence 1
    max-age: "48"      # hours, required
```

`release-manifest/candidate.sh` and `release-manifest/check.sh` do the same
outside a workflow, under bash 3.2 and newer. Both need `jq`, and `candidate.sh`
also `gh` and `cosign`.

#### Covered repositories

`repositories` names a file with one line `<repo> <asset> <since>` per
repository of metio. `{version}` in the asset stands for the tag of the release,
and releases published at or before `since` are left out. A line that starts
with `#` is a comment:

```text
ansible-wrapper SHA256SUMS 2027-01-01T00:00:00Z
aro aro_{version}_SHA256SUMS 2027-01-01T00:00:00Z
breto breto_{version}_SHA256SUMS 2027-01-01T00:00:00Z
jaas jaas_{version}_SHA256SUMS 2027-01-01T00:00:00Z
kajero SHA256SUMS 2027-01-01T00:00:00Z
krei krei_{version}_SHA256SUMS 2027-01-01T00:00:00Z
matrix-alertmanager-receiver matrix-alertmanager-receiver_{version}_SHA256SUMS 2027-01-01T00:00:00Z
packages packages_{version}_SHA256SUMS 2027-01-01T00:00:00Z
pasejo SHA256SUMS 2027-01-01T00:00:00Z
pasejo-android SHA256SUMS 2027-01-01T00:00:00Z
redclock SHA256SUMS 2027-01-01T00:00:00Z
stageset-controller stageset-controller_{version}_SHA256SUMS 2027-01-01T00:00:00Z
terraform-provider-pasejo terraform-provider-pasejo_{version}_SHA256SUMS 2027-01-01T00:00:00Z
tik SHA256SUMS 2027-01-01T00:00:00Z
toolchains toolchains_{version}_SHA256SUMS 2027-01-01T00:00:00Z
yosql SHA256SUMS 2027-01-01T00:00:00Z
```

Set `since` to an instant shortly before the first run of the channel. Releases
published at or before it stay uncovered for good. The earliest usable start is
2026-11-01T15:23:14Z: every later release of these repositories carries its
checksum file and the bundle `<asset>.bundle`.

A candidate lists each release published after the instant of the previous
manifest and at or before its own, which lies `settle` minutes before the run.
Drafts and prereleases are left out.

The start decides what the first run costs. A candidate spends 3 REST requests
per release it judges, plus one per 100 releases of each repository and of the
channel, and a few seconds per release. The default `GITHUB_TOKEN` allows
1,000 REST requests per hour and repository. From the earliest start the 16
repositories had 682 releases on 2026-12-30, about 2,000 requests, which that
token cannot serve. A run that hits the limit writes nothing, and the next one
starts over. An early start therefore needs a token with a higher limit in the
input `token`, and a job timeout well above the 30 minutes of the example.

A release is listed when its bundle verifies for the `release.yml` of its
repository on `main`, and when the bundle was signed at most 600 seconds before
and at most 60 seconds after the release was published. The second rule keeps an
old checksum file and its bundle, which still verify, from passing as a new
release.

Two gaps remain for somebody who can write releases, both within 600 seconds of
signing. They can swap two builds of one repository, if the original is removed
first or belongs to an earlier manifest. They can also publish one checksum file
and its bundle under a second tag. A candidate refuses a log entry it already
lists, but does not compare with earlier manifests. Both tags are listed when
the instant of a manifest falls between the two publications.

One release that cannot be listed fails the whole candidate, after every release
was judged and every problem reported. A listing or download that still fails at
the third attempt ends the run at once, without judging the rest: run it again.
For a release that stays refused, add a line `<repo> <tag> <reason>` to the file
`exclusions` names, and release again.

#### Format

A manifest is ASCII with LF line endings, a final newline and no blank line:

```text
metio-release-manifest 1
sequence 2
instant 2026-12-02T00:00:00Z
previous 147f33d46aa58378fea63610701d934e42002188fa32484d15477f8f151d7052
ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb  metio/tik/2026.12.1060000/SHA256SUMS
```

- `sequence` counts from 1, without leading zeros and with at most 9 digits.
- `instant` is a real date in UTC, later than the instant of the predecessor.
- `previous` is the SHA-256 of the predecessor's bytes, or `none` in sequence 1.
- Each further line is the SHA-256 of an asset, two spaces and
  `metio/<repo>/<tag>/<asset>`. The three names consist of letters, digits and
  `. _ + -`, and none is `.` or `..`.
- The lines ascend by repository, then tag, then asset, each compared bytewise
  as its own field, so `metio/tik` comes before `metio/tik-store`. No path
  appears twice.
- A manifest without entries is valid. The channel publishes one on every turn
  of its cadence, so silence differs from nothing to report.

A manifest is published as three assets of one release, and is no manifest when
a signature is missing or invalid:

| Asset | Content |
| --- | --- |
| `manifest` | the manifest |
| `manifest.mldsa87-p384.sig` | its composite signature, id-MLDSA87-ECDSA-P384-SHA512 |
| `manifest.slh-dsa-sha2-256s.sig` | its SLH-DSA-SHA2-256s signature, pure |

Both signatures cover the exact bytes of `manifest` under the context
`metio-release-manifest`.

`sha256sum -c manifest` and `shasum -a 256 -c manifest` check downloaded assets
that lie at the paths a manifest names, and ignore its four header lines with a
warning. Without entries `shasum` exits 1, which says nothing about the manifest.

#### Signing and publishing a manifest

The candidate is untrusted input to the signer. Its directory holds the
evidence: `manifest`, `previous`, every asset and bundle at the path the
manifest names, and `releases.tsv` with the path, publication, log time, log
index and digest of each entry. Before signing, check:

1. both signatures of `previous`, with the pinned keys, and that it is the
   manifest signed last;
2. the manifest: `check.sh --previous previous --max-age 24 manifest`;
3. the assets: `sha256sum -c manifest`, when the manifest has entries;
4. each bundle:

   ```shell
   cosign verify-blob "metio/$repo/$tag/$asset" \
     --bundle "metio/$repo/$tag/$asset.bundle" \
     --certificate-identity "https://github.com/metio/$repo/.github/workflows/release.yml@refs/heads/main" \
     --certificate-oidc-issuer https://token.actions.githubusercontent.com
   ```

5. the log time of each bundle, `integratedTime` in its only log entry, against
   the publication in `releases.tsv`. The top level of the bundle must hold
   exactly `mediaType`, `messageSignature` and `verificationMaterial`: cosign
   also accepts an older format, in which it does not check a log time written
   there. The publication is GitHub's word and carries no signature.

Attach the three assets to a draft release tagged `manifest-<sequence>`, then
publish it. GitHub never frees the tag of a deleted immutable release, so publish
as `manifest-<sequence>.1`, `.2` and so on when that tag is burnt. `candidate`
warns about a channel release that lacks one of the three assets and ignores it.
The remaining sequences must run from 1 without a gap or a repetition.

#### Reading a manifest

The manifest that covers a release is the one with the lowest sequence whose
instant is at or after the release's `published_at`. A release it does not list
is not released, and no later manifest adds it. The remedy is a new release.

`max-age` follows the cadence of the channel. Give it at least twice the
cadence, so one failed turn does not turn into refusals, and run `check` on the
newest manifest on a schedule of its own to learn when the channel falls silent.

Other readers of the format test against
[`cases.tsv`](test/release-manifest/cases.tsv) and its examples at a pinned
version of this repository that Renovate keeps current, instead of a copy.

### `container-release`

Builds and pushes a multi-arch image (SBOM + provenance + OCI labels) and signs
it with cosign keyless. Needs `permissions: { id-token: write, packages: write, contents: read }`:

```yaml
- id: image
  uses: metio/ci/container-release@<sha>
  with:
    image: ghcr.io/metio/jaas
    version: ${{ steps.version.outputs.version }}
```

`licenses` sets the `org.opencontainers.image.licenses` label and defaults to
`0BSD`. An image of an AGPL project passes its own SPDX expression:

```yaml
- id: image
  uses: metio/ci/container-release@<sha>
  with:
    image: ghcr.io/metio/kajero
    version: ${{ steps.version.outputs.version }}
    licenses: AGPL-3.0-or-later
```

The step refuses a `licenses` value that is empty or holds anything besides
letters, digits and `. : + - ( )` separated by single spaces, so the value cannot
add or override another label.

The build reads and writes the layer cache `<image>:buildcache` in the registry,
which every job allowed to push packages can write. `build-cache: "false"` builds
every layer from scratch and leaves that cache alone.

## One required check per layer

Each workflow ends in **one** aggregate job — `Verify` for the PR gate (build,
unit + integration tests, lint, security, docs, container scan) and, where a repo
has it, `System Tests` for the real-cluster end-to-end layer. Mark **only** those
aggregates required in branch protection, then turn on auto-merge. Each runs
`if: always()`, `needs` every other job in its workflow, and fails unless each is
`success` or `skipped`. Because each is a single, fixed-name check:

- a skipped optional gate doesn't block merge;
- the envtest matrix's per-version job names can change freely;
- adding or removing jobs never touches branch protection.

That's the zero-maintenance auto-merge gate.

## Convention policies

The workflows and actions in this repo are checked against [conftest](https://www.conftest.dev/)
policies (Rego) in [`policy/`](policy) — the org conventions a YAML linter can't
know. The `policy` job in `verify.yml` runs them on every PR: `conftest verify`
runs the policies' own unit tests, then `conftest test` checks the shipped files.
Run the same locally with `conftest verify --policy policy`, with conftest from
`breto install conftest`.

A violation of a rule fails the gate and blocks the merge, except where the rule
only warns:

- **SHA-pinned actions** — every `uses:` is a 40-char commit SHA (Renovate keeps
  it current); a mutable tag or branch ref lets the ref's owner change what runs
  after review. Local `./` and `docker://` refs are exempt.
- **No local action refs in reusable workflows** — a `uses: ./name` in a reusable
  workflow resolves against the *caller's* checkout, where the sibling is absent;
  reusable workflows must use the absolute `metio/ci/<name>@<sha>` form.
- **No untrusted run interpolation** — attacker-influenced contexts
  (`github.event` and its fields `github.event.*`, `github.head_ref`,
  `github.base_ref`) are never expanded straight into a `run:` shell; route them
  through `env:` and reference the variable.
- **Workflow permissions** — every workflow declares a top-level `permissions:`
  block instead of inheriting the broad default token scope.
- **Release concurrency** — a release workflow using [`release-notes`](#release-notes)
  declares a top-level `concurrency` block, so two near-simultaneous runs can't
  read the same previous tag and emit overlapping notes.
- **Releases from the default branch** — a job that runs [`needs-release`](#needs-release)
  or `gh release create` carries `if: github.ref == format('refs/heads/{0}', github.event.repository.default_branch)`,
  or needs a job that does, so a `workflow_dispatch` on another ref releases nothing.
- **Releases without caches** — a job that runs [`needs-release`](#needs-release) or
  `gh release create`, and every job it needs, declares `cache-mode: none` on the
  job or at the top level of the workflow. The key of the job wins, also on a job
  that calls a reusable workflow, where it limits the called workflow. Any other
  mode, or none declared, is a warning. A job whose
  `cache-mode` is `none` runs no step that restores or saves a cache:
  `actions/cache`, [`leaks`](#leaks) and [`harper`](#harper) not at all,
  [`breto`](#breto), [`clojure-deps`](#clojure-deps) and `actions/setup-go` only
  with `cache: false`, [`container-release`](#container-release) only with
  `build-cache: false`, and the other `setup-*` actions only without `cache`.
- **Job timeouts** — every job declares `timeout-minutes`, so a hung step can't
  hold a runner for GitHub's 360-minute default. Jobs that call a reusable
  workflow are exempt (GitHub rejects `timeout-minutes` there).
- **Non-root containers** — the last `USER` in the final stage of every
  `Containerfile` and `Dockerfile` is neither `root` nor uid `0`; without a
  `USER`, the image runs as whatever its base image defaults to. An image that
  ships only data, or has to run as root, such as a development shell, states
  why in a label of its final stage instead:
  `LABEL wtf.metio.ci.root-allowed="data image, runs nothing"`. The reason
  must not be empty, and a label of an earlier stage does not count.

### Run the policies in another repo

The [`policy-check`](policy-check) composite action carries the policies with it,
so any metio repo gets the same checks with two lines — check out the repo, then
run the action:

```yaml
# in a project's verify.yml
jobs:
  policy:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@<sha>
      - uses: metio/ci/policy-check@<sha>
        # with: { paths: .github/workflows }   # default: workflows + every action.yml
```

It installs conftest, runs the policy unit tests, then checks the repo's
`.github/workflows` and every `action.yml`/`action.yaml`. Add the `policy` job to
the repo's [`Verify`](#one-required-check-per-layer) aggregate so a violation
blocks the merge. The policies live at the action's pinned ref, so bumping the
`policy-check` pin (Renovate does this) updates the rules too. `fail-on-warn: "true"`
makes the warnings fail as well.

## Developer Certificate of Origin

Every commit must carry a `Signed-off-by:` trailer (`git commit --signoff`), so
each contribution records agreement to the [DCO](https://developercertificate.org/).
The [`dco`](dco) composite action enforces it over the pull request range, and
the [Baseline](#baseline) workflow runs it in every repository, so the required
`Baseline` check fails a pull request with an unsigned commit. Bots (Renovate,
Dependabot) can not sign off, so their pull requests skip it. The gate fails,
rather than passing with nothing checked, when the checkout is shallow or lacks
the range, so a job calling the action checks out with `fetch-depth: 0`.

## Versioning

The [`calver`](#calver) action is the org's single version calculator:
`YYYY.M.D` with the UTC time-of-day appended to the day (e.g. `2026.6.20143022`).
Second precision lifts the one-release-per-day ceiling of a date-only scheme, and
the three leading-zero-free components keep it valid semver, so container images,
Helm charts, and Terraform providers can all consume it.

**Imported Go libraries** can't use that shape: a CalVer major (`2026`) is ≥ 2, so
Go's module rules would force a `/v2026` suffix in the import path that changes
every year. CalVer's **library mode** keeps them under one scheme anyway —
`v1.YYYYMMDD.SSSSS` (e.g. `v1.20260620.52222`): the major is pinned at `1` (a
valid `v1.x.y` module, no path suffix), the padded date sits in the minor so
versions stay ordered, and seconds-since-midnight fills the patch for second
precision with no leading zero. Every release is therefore a *minor* bump within
`v1`, which Renovate offers (and can auto-merge) downstream without it ever being
gated as a major update. The trade-off: pinning the major at `1` gives up
semver's breaking-change signal, so consumers should pin versions rather than
assume `v1.x` is non-breaking.

Consume these workflows and actions pinned to a commit SHA — first-party
`metio/ci/*` refs included, exactly like any third-party action — with Renovate
keeping the pins current. A mutable `@main` ref would let a change run in a
consumer's pipeline before it was reviewed; the SHA pin plus Renovate is the
zero-manual-work path. The examples above abbreviate the ref as `@<sha>` for
brevity.

## License

[0BSD](LICENSES/0BSD.txt).
