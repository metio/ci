# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

package main

import rego.v1

guard_if := "github.ref == format('refs/heads/{0}', github.event.repository.default_branch)"

unguarded(msgs) if {
	some msg in msgs
	contains(msg, "not restricted to the default branch")
}

test_flags_unguarded_needs_release_job if {
	bad := {
		"on": {"workflow_dispatch": {}},
		"jobs": {"release": {"steps": [{"id": "gate", "uses": "./needs-release"}]}},
	}
	unguarded(deny) with input as bad
}

test_flags_unguarded_gh_release_create if {
	bad := {
		"on": {"workflow_call": {}},
		"jobs": {"tag": {"steps": [{"run": "gh release create \"$VERSION\""}]}},
	}
	unguarded(deny) with input as bad
}

test_allows_guarded_release_job if {
	doc := {
		"on": {"workflow_dispatch": {}},
		"jobs": {"release": {
			"if": guard_if,
			"steps": [{"uses": "metio/ci/needs-release@abc"}, {"run": "gh release create v"}],
		}},
	}
	not unguarded(deny) with input as doc
}

test_allows_job_needing_guarded_job_transitively if {
	doc := {
		"on": {"workflow_call": {}},
		"jobs": {
			"gate": {"if": guard_if, "steps": [{"uses": "metio/ci/needs-release@abc"}]},
			"mid": {"needs": "gate", "steps": [{"run": "true"}]},
			"tag": {"needs": ["mid"], "if": "needs.gate.outputs.release == 'true'", "steps": [{"run": "gh release create v"}]},
		},
	}
	not unguarded(deny) with input as doc
}

test_flags_job_needing_unguarded_job if {
	bad := {
		"on": {"workflow_call": {}},
		"jobs": {
			"gate": {"steps": [{"run": "true"}]},
			"tag": {"needs": ["gate"], "steps": [{"run": "gh release create v"}]},
		},
	}
	unguarded(deny) with input as bad
}

test_ignores_jobs_that_do_not_release if {
	not unguarded(deny) with input as compliant_workflow
}
