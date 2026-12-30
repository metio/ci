# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

package main

import rego.v1

release_step := {"run": "gh release create v"}

# The jobs the warning names.
warned := {job_id |
	some job_id in {"release", "build", "call", "test"}
	some msg in warn
	contains(msg, sprintf("job %q is part of a release", [job_id]))
}

cache_denied(msgs) if {
	some msg in msgs
	contains(msg, "although the job's cache-mode is none")
}

# A release job with cache-mode none that runs one more step.
none_job(step) := {
	"on": {"push": {}},
	"jobs": {"release": {"cache-mode": "none", "steps": [step, release_step]}},
}

test_warns_for_release_job_and_the_jobs_it_needs if {
	doc := {
		"on": {"push": {}},
		"jobs": {
			"build": {"steps": [{"run": "make"}]},
			"call": {"needs": ["build"], "uses": "metio/ci/.github/workflows/clojure.yml@abc"},
			"release": {"needs": "call", "steps": [release_step]},
			"test": {"steps": [{"run": "make test"}]},
		},
	}
	warned == {"release", "build", "call"} with input as doc
}

test_warns_for_needs_release_job if {
	doc := {"on": {"push": {}}, "jobs": {"release": {"steps": [{"uses": "metio/ci/needs-release@abc"}]}}}
	warned == {"release"} with input as doc
}

test_job_key_covers_only_its_job if {
	doc := {
		"on": {"push": {}},
		"jobs": {
			"build": {"steps": [{"run": "make"}]},
			"release": {"needs": ["build"], "cache-mode": "none", "steps": [release_step]},
		},
	}
	warned == {"build"} with input as doc
}

# A release whose needed job calls a reusable workflow, with the given keys on
# that job and at the top level.
calling_release(job_key, top_key) := object.union(
	{
		"on": {"push": {}},
		"jobs": {
			"call": object.union({"uses": "metio/ci/.github/workflows/clojure.yml@abc"}, job_key),
			"release": {"needs": ["call"], "cache-mode": "none", "steps": [release_step]},
		},
	},
	top_key,
)

test_calling_job_counts_like_any_other if {
	none := {"cache-mode": "none"}
	write := {"cache-mode": "write"}
	warned == set() with input as calling_release(none, {})
	warned == {"call"} with input as calling_release(write, none)
	warned == set() with input as calling_release(none, write)
	warned == set() with input as calling_release({}, none)
	warned == {"call"} with input as calling_release({}, {})
}

test_top_level_key_covers_every_job if {
	doc := {
		"on": {"push": {}},
		"cache-mode": "none",
		"jobs": {
			"build": {"steps": [{"run": "make"}]},
			"release": {"needs": ["build"], "steps": [release_step]},
		},
	}
	warned == set() with input as doc
}

test_job_key_overrides_the_top_level if {
	doc := {
		"on": {"push": {}},
		"cache-mode": "none",
		"jobs": {"release": {"cache-mode": "read", "steps": [{"uses": "actions/cache@abc"}, release_step]}},
	}
	warned == {"release"} with input as doc
	not cache_denied(deny) with input as doc
}

test_other_modes_do_not_count if {
	doc := {"on": {"push": {}}, "jobs": {"release": {"cache-mode": "read", "steps": [release_step]}}}
	warned == {"release"} with input as doc
}

test_flags_cache_steps_in_a_none_job if {
	every step in [
		{"uses": "actions/cache@abc"},
		{"uses": "actions/cache/restore@abc"},
		{"uses": "actions/cache/save@abc"},
		{"uses": "metio/ci/leaks@abc"},
		{"uses": "./harper"},
		{"uses": "metio/ci/breto@abc"},
		{"uses": "./breto", "with": {"packages": "yq"}},
		{"uses": "metio/ci/breto@abc", "with": {"cache": "true"}},
		{"uses": "metio/ci/clojure-deps@abc", "with": {"prepare": "clojure -P"}},
		{"uses": "metio/ci/container-release@abc", "with": {"cache": "false"}},
		{"uses": "actions/setup-go@abc"},
		{"uses": "actions/setup-java@abc", "with": {"cache": "maven"}},
		{"uses": "actions/setup-node@abc", "with": {"cache": "npm"}},
		{"uses": "actions/setup-python@abc", "with": {"cache": "pip"}},
	] {
		cache_denied(deny) with input as none_job(step)
	}
}

test_allows_steps_with_their_cache_off if {
	every step in [
		{"uses": "metio/ci/breto@abc", "with": {"cache": "false"}},
		{"uses": "./breto", "with": {"cache": false}},
		{"uses": "metio/ci/clojure-deps@abc", "with": {"cache": "false", "lock": "deps-lock.edn"}},
		{"uses": "metio/ci/container-release@abc", "with": {"build-cache": "false"}},
		{"uses": "actions/setup-go@abc", "with": {"cache": false}},
		{"uses": "actions/setup-java@abc", "with": {"distribution": "temurin"}},
		{"uses": "actions/setup-node@abc"},
		{"uses": "actions/setup-python@abc", "with": {"cache": ""}},
		{"uses": "metio/ci/clojure-lock@abc"},
		{"uses": "actions/checkout@abc"},
		{"run": "make"},
	] {
		not cache_denied(deny) with input as none_job(step)
	}
}

test_leaves_jobs_outside_a_release_alone if {
	doc := {
		"on": {"pull_request": {}},
		"jobs": {"test": {"steps": [{"uses": "actions/cache@abc"}, {"uses": "metio/ci/breto@abc"}]}},
	}
	warned == set() with input as doc
	not cache_denied(deny) with input as doc
}

test_compliant_fixtures_stay_clean if {
	warned == set() with input as compliant_workflow
	not cache_denied(deny) with input as compliant_workflow
	not cache_denied(deny) with input as compliant_action
}
