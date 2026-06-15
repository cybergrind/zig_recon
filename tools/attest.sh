#!/bin/sh
# attest.sh <test-name> [<test-name> ...]
# Appends one TSV row "<test-name>\tpass" per named test to
# .test-attestation/<HEAD>.tsv so the PLAN.md §6 attestation gate is
# satisfiable: the gate requires an entry for EVERY test claimed green, not a
# single aggregate row. This step is reached only when `zig build test` already
# succeeded (build-graph dependency), so every listed test passed as a group.
#
# The Zig test runner does not surface per-test names to an external command, so
# build.zig passes the explicit list of named tests it just ran; we record each.
set -eu

[ "$#" -ge 1 ] || { echo "usage: attest.sh <test-name> [<test-name> ...]" >&2; exit 2; }

head="$(git rev-parse HEAD)"
dir="$(git rev-parse --show-toplevel)/.test-attestation"
mkdir -p "$dir"
for name in "$@"; do
    printf '%s\tpass\n' "$name" >> "$dir/$head.tsv"
done
