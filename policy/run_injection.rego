# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# Contexts an attacker can influence on the events we run on. GitHub's hardening
# guidance is to never expand them straight into a shell, where their contents
# become code; route them through env: and reference the shell variable instead.
# matrix/steps/inputs/needs contexts are not attacker-controlled and are fine.
package main

import rego.v1

untrusted_run_contexts := [
	"github.event",
	"github.head_ref",
	"github.base_ref",
]

deny contains msg if {
	some entry in run_steps
	some ctx in untrusted_run_contexts

	# Match the context only inside a `${{ … }}` expansion — that is what gets
	# substituted into the script; the same string in env: is referenced as a
	# shell variable and is safe. An expansion ends at its first `}}`, so a single
	# brace such as the one of format('{0}', …) stays inside it, and it may span
	# lines.
	some expr in regex.find_n(`(?s)\$\{\{.*?\}\}`, entry.run, -1)

	# Dots in the context are escaped to stay literal. The word boundaries catch
	# the whole object, as in toJSON(github.event), and leave out
	# github.event_name, which GitHub sets.
	pattern := concat("", [`\b`, replace(ctx, ".", `\.`), `\b`])
	regex.match(pattern, expr)

	msg := sprintf("%s: run: expands untrusted ${{ %s… }} directly into the shell; pass it via env: and reference the variable", [entry.where, ctx])
}
