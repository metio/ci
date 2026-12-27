# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

package main

import rego.v1

test_flags_event_context_in_run if {
	bad := {
		"on": {"issues": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{"run": "echo ${{ github.event.issue.title }}"}]}},
	}
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "github.event…")
}

test_flags_head_ref_in_run if {
	bad := {
		"on": {"pull_request_target": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{"run": "git checkout ${{ github.head_ref }}"}]}},
	}
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "github.head_ref")
}

test_allows_trusted_contexts_in_run if {
	doc := {
		"on": {"workflow_call": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{"run": "echo ${{ matrix.k8s }} ${{ steps.x.outputs.y }}"}]}},
	}
	msgs := deny with input as doc
	every msg in msgs {
		not contains(msg, "directly into the shell")
	}
}

test_allows_untrusted_context_routed_through_env if {
	# The event value reaches the step via env:, referenced as a shell variable —
	# the safe pattern. Only run: text is inspected, so the env mapping is fine.
	doc := {
		"on": {"issues": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{
			"env": {"TITLE": "${{ github.event.issue.title }}"},
			"run": "echo \"$TITLE\"",
		}]}},
	}
	msgs := deny with input as doc
	every msg in msgs {
		not contains(msg, "directly into the shell")
	}
}

# A format placeholder closes a brace of its own ahead of the context.
test_flags_event_context_after_a_closing_brace if {
	bad := {
		"on": {"pull_request_target": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{"run": "echo \"${{ format('{0}', github.event.pull_request.title) }}\""}]}},
	}
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "github.event…")
}

test_flags_whole_event_object if {
	bad := {
		"on": {"issues": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{"run": "echo '${{ toJSON(github.event) }}'"}]}},
	}
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "github.event…")
}

test_flags_event_context_in_a_multi_line_expression if {
	bad := {
		"on": {"issues": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{"run": "echo ${{\n  github.event.issue.title\n}}"}]}},
	}
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "github.event…")
}

# github.event_name is a fixed set of names GitHub chooses, not event data.
test_allows_event_name_in_run if {
	doc := {
		"on": {"issues": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{"run": "echo ${{ github.event_name }}"}]}},
	}
	msgs := deny with input as doc
	every msg in msgs {
		not contains(msg, "directly into the shell")
	}
}

test_allows_event_context_in_script_text_after_an_expression if {
	doc := {
		"on": {"issues": {}},
		"permissions": {"contents": "read"},
		"jobs": {"build": {"steps": [{"run": "echo ${{ matrix.os }}\n# reads github.event.issue.title from $TITLE"}]}},
	}
	msgs := deny with input as doc
	every msg in msgs {
		not contains(msg, "directly into the shell")
	}
}
