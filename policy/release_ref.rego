# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# A job that cuts a release publishes only from the default branch. A
# workflow_dispatch runs on whichever ref the dispatcher names, so without the
# guard a dispatch on an unmerged branch would tag that branch's commit with the
# newest version, past review and branch protection. A release job is one that
# runs the needs-release gate or `gh release create`; it carries the guard in
# its own `if:` or needs, directly or transitively, a job that does, since a
# skipped job skips every job that needs it.
package main

import rego.v1

default_branch_guard := "github.ref == format('refs/heads/{0}', github.event.repository.default_branch)"

deny contains msg if {
	is_workflow
	some job_id, job in input.jobs
	release_job(job)
	not guarded(job_id)
	msg := sprintf("job %q cuts a release but is not restricted to the default branch; add `if: %s` to it or to a job it needs", [job_id, default_branch_guard])
}

release_job(job) if {
	some step in job.steps
	endswith(uses_path(step.uses), "needs-release")
}

release_job(job) if {
	some step in job.steps
	contains(step.run, "gh release create")
}

job_needs(job) := [job.needs] if is_string(job.needs)

job_needs(job) := job.needs if is_array(job.needs)

job_needs(job) := [] if not job.needs

needs_graph[job_id] := job_needs(job) if some job_id, job in input.jobs

guarded(job_id) if {
	some id in graph.reachable(needs_graph, {job_id})
	contains(sprintf("%v", [input.jobs[id]["if"]]), default_branch_guard)
}
