#!/usr/bin/env bash
# Shared private supervision-marker identity encoding.
# The versioned namespace deliberately ignores legacy lossy marker names: an
# ambiguous suppressor may replay once but must never hide another identity.
# The dot delimiter cannot occur in any legacy key, even a version-like task ID.
# Hex preserves every input byte; -v prevents od folding repeated blocks to '*'.
fm_supervision_marker_key() {  # <complete identity> -> filesystem-safe key
  printf 'v2.'
  printf '%s' "$1" | LC_ALL=C od -An -v -tx1 | tr -d ' \n'
}
