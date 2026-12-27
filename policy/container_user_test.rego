# SPDX-FileCopyrightText: The ci Authors
# SPDX-License-Identifier: 0BSD

package main

import rego.v1

# conftest's dockerfile parser hands each instruction over as one entry, with
# Stage counting the FROM blocks from zero.
instruction(cmd, stage, value) := {
	"Cmd": cmd,
	"Flags": [],
	"JSON": false,
	"Stage": stage,
	"SubCmd": "",
	"Value": value,
}

test_flags_a_final_stage_without_a_user if {
	bad := [
		instruction("from", 0, ["docker.io/library/eclipse-temurin:25-jdk", "AS", "build"]),
		instruction("from", 1, ["docker.io/library/eclipse-temurin:25-jre"]),
		instruction("entrypoint", 1, ["java"]),
	]
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "declares no USER")
}

test_allows_a_non_root_user if {
	ok := [
		instruction("from", 0, ["docker.io/library/eclipse-temurin:25-jre"]),
		instruction("user", 0, ["65532:65532"]),
	]
	msgs := deny with input as ok
	every msg in msgs {
		not contains(msg, "USER")
	}
}

test_flags_an_explicit_root_user if {
	bad := [
		instruction("from", 0, ["docker.io/library/alpine"]),
		instruction("user", 0, ["root"]),
	]
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "runs as")
}

test_flags_uid_zero if {
	bad := [
		instruction("from", 0, ["docker.io/library/alpine"]),
		instruction("user", 0, ["0:0"]),
	]
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "runs as")
}

# A build stage running as root is ordinary — it installs things. Only the stage
# that ships is checked, and a USER in an earlier one does not satisfy it.
test_a_user_in_an_earlier_stage_does_not_count if {
	bad := [
		instruction("from", 0, ["docker.io/library/eclipse-temurin:25-jdk", "AS", "build"]),
		instruction("user", 0, ["65532"]),
		instruction("from", 1, ["docker.io/library/eclipse-temurin:25-jre"]),
	]
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "declares no USER")
}

test_ignores_a_workflow if {
	workflow := {"jobs": {"build": {"steps": [{"uses": "actions/checkout@sha"}]}}}
	msgs := deny with input as workflow
	every msg in msgs {
		not contains(msg, "USER")
	}
}

test_a_labelled_reason_allows_a_final_stage_without_a_user if {
	ok := [
		instruction("from", 0, ["docker.io/library/alpine", "AS", "build"]),
		instruction("from", 1, ["scratch"]),
		instruction("label", 1, ["wtf.metio.ci.root-allowed", "\"data only\"", "="]),
	]
	count(deny) == 0 with input as ok
}

test_a_labelled_reason_allows_a_root_user if {
	ok := [
		instruction("from", 0, ["docker.io/library/alpine"]),
		instruction("label", 0, ["org.opencontainers.image.title", "dev", "=", "wtf.metio.ci.root-allowed", "\"dev shell\"", "="]),
		instruction("user", 0, ["root"]),
	]
	count(deny) == 0 with input as ok
}

test_an_empty_reason_allows_nothing if {
	bad := [
		instruction("from", 0, ["docker.io/library/alpine"]),
		instruction("label", 0, ["wtf.metio.ci.root-allowed", "\"\"", "="]),
	]
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "declares no USER")
}

test_a_label_of_a_build_stage_allows_nothing if {
	bad := [
		instruction("from", 0, ["docker.io/library/alpine", "AS", "build"]),
		instruction("label", 0, ["wtf.metio.ci.root-allowed", "\"build\"", "="]),
		instruction("from", 1, ["docker.io/library/alpine"]),
	]
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "declares no USER")
}

test_a_label_value_named_like_the_key_allows_nothing if {
	bad := [
		instruction("from", 0, ["docker.io/library/alpine"]),
		instruction("label", 0, ["note", "wtf.metio.ci.root-allowed", "=", "x", "y", "="]),
	]
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "declares no USER")
}

# Switching to root to install packages and back is the usual shape of a
# single-stage image; what the image runs as is the last USER.
test_allows_a_final_stage_that_ends_on_a_non_root_user if {
	ok := [
		instruction("from", 0, ["docker.io/library/debian:13"]),
		instruction("user", 0, ["root"]),
		instruction("run", 0, ["apt-get install -y ca-certificates"]),
		instruction("user", 0, ["65532:65532"]),
		instruction("entrypoint", 0, ["/app"]),
	]
	count(deny) == 0 with input as ok
}

test_flags_a_final_stage_that_ends_on_root if {
	bad := [
		instruction("from", 0, ["docker.io/library/debian:13"]),
		instruction("user", 0, ["65532"]),
		instruction("user", 0, ["root"]),
	]
	msgs := deny with input as bad
	some msg in msgs
	contains(msg, "runs as \"root\"")
}

test_a_root_user_of_a_build_stage_does_not_count if {
	ok := [
		instruction("from", 0, ["docker.io/library/debian:13", "AS", "build"]),
		instruction("user", 0, ["root"]),
		instruction("from", 1, ["docker.io/library/debian:13"]),
		instruction("user", 1, ["65532"]),
	]
	count(deny) == 0 with input as ok
}
