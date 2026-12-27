# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# A release builds from nothing another workflow cached. Any workflow that runs
# on the default branch can write a cache a release would restore, so a release
# job and every job it needs declare `cache-mode: none`, and a job that declares
# it runs no step that restores or saves a cache, which keeps the promise
# whether or not the runner enforces the key.
#
# The missing key is a warning, because it asks a repository to change how its
# release resolves dependencies; policy-check's fail-on-warn makes it binding.
package main

import rego.v1

warn contains msg if {
	is_workflow
	some release_id, job in input.jobs
	release_job(job)
	some job_id in graph.reachable(needs_graph, {release_id})
	input.jobs[job_id]
	not uncached(job_id)
	msg := sprintf("job %q is part of a release but may use caches other workflows wrote; add `cache-mode: none` to %s", [job_id, cache_mode_place(job_id)])
}

deny contains msg if {
	is_workflow
	some job_id, job in input.jobs
	uncached(job_id)
	some i, step in job.steps
	uses_cache(step)
	msg := sprintf("job %q step %d uses %s with a cache although the job's cache-mode is none; turn its cache off or drop the step", [job_id, i, uses_path(step.uses)])
}

# A job-level key wins over the workflow's. On a job that calls a reusable
# workflow only the workflow's key counts.
uncached(job_id) if effective_cache_mode(job_id) == "none"

effective_cache_mode(job_id) := input.jobs[job_id]["cache-mode"] if {
	not input.jobs[job_id].uses
	input.jobs[job_id]["cache-mode"]
} else := input["cache-mode"]

cache_mode_place(job_id) := "the top level of the workflow, since the job calls a reusable workflow" if {
	input.jobs[job_id].uses
} else := "it or to the top level of the workflow"

# These have no switch, or run breto with its cache on.
always_cached := {
	"actions/cache",
	"actions/cache/restore",
	"actions/cache/save",
	"metio/ci/leaks",
	"metio/ci/harper",
}

# The input that turns the cache of an action off when it is false.
cache_switch := {
	"metio/ci/breto": "cache",
	"metio/ci/clojure-deps": "cache",
	"metio/ci/container-release": "build-cache",
	"actions/setup-go": "cache",
}

# These cache only when `cache` names a package manager.
cached_on_request := {"actions/setup-java", "actions/setup-node", "actions/setup-python"}

uses_cache(step) if {
	some action in always_cached
	runs_action(step, action)
}

uses_cache(step) if {
	some action, name in cache_switch
	runs_action(step, action)
	not switched_off(step, name)
}

uses_cache(step) if {
	some action in cached_on_request
	runs_action(step, action)
	not object.get(step, ["with", "cache"], "") in {"", false, null}
}

switched_off(step, name) if step["with"][name] in {false, "false"}

runs_action(step, action) if uses_path(step.uses) == action

# metio/ci refers to its own actions by path, ./breto for metio/ci/breto.
runs_action(step, action) if {
	startswith(action, "metio/ci/")
	is_local_ref(step.uses)
	endswith(uses_path(step.uses), trim_prefix(action, "metio/ci"))
}
