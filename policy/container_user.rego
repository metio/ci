# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

# A container image must not run its process as root. Only the FINAL stage is
# checked: build stages install toolchains and legitimately run as root, and what
# ships is the last one.
#
# The rule exists because the failure is silent and arrives sideways. A base image
# carries a default user, so a Containerfile that never says USER inherits
# whatever the base decided — and changing base changes the answer. A portal that
# moved from a distroless `:nonroot` image to a Temurin one gained root without a
# line of its Containerfile changing, and nothing in the build or the tests could
# have noticed.
package main

import rego.v1

is_containerfile if {
	some entry in input
	entry.Cmd == "from"
}

# The stage that ships. Multi-stage builds number from zero, so the highest is
# the one whose filesystem becomes the image.
final_stage := max({entry.Stage | some entry in input; entry.Cmd == "from"})

# The image runs as the last USER of that stage; an earlier one governs only the
# instructions up to the next. The parser keeps the order of the file, so the
# highest index is the last.
final_stage_user := lower(input[i].Value[0]) if {
	i := max({j | some j, entry in input; entry.Cmd == "user"; entry.Stage == final_stage})
}

# `root`, `0`, and either of those as the user half of `user:group`.
is_root_user(value) if value in {"root", "0"}

is_root_user(value) if startswith(value, "root:")

is_root_user(value) if startswith(value, "0:")

# An image that ships only data, or must run as root, says why in a label of
# its final stage: LABEL wtf.metio.ci.root-allowed="REASON". The dockerfile
# parser drops comments, so the reason has to be an instruction.
root_allowed if {
	some entry in input
	entry.Cmd == "label"
	entry.Stage == final_stage
	some i, key in entry.Value
	i % 3 == 0
	key == "wtf.metio.ci.root-allowed"
	trim(entry.Value[i + 1], "\"' ") != ""
}

deny contains msg if {
	is_containerfile
	not root_allowed
	not final_stage_user
	msg := "the final build stage declares no USER, so the image runs as whatever its base image defaults to — add a USER with a non-root uid, or LABEL wtf.metio.ci.root-allowed=\"REASON\""
}

deny contains msg if {
	is_containerfile
	not root_allowed
	is_root_user(final_stage_user)
	msg := sprintf("the final build stage runs as %q; run as a non-root uid instead", [final_stage_user])
}
