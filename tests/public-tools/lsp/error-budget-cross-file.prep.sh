#!/usr/bin/env sh
set -eu

awk 'BEGIN { for (i = 0; i < 12; i++) printf "(define (lib_bad_%d) : i64 lib_missing_%d)\n", i, i }' > "$FIXTURE_TMP/lib.tl"
printf '(define (other_bad) : i64 other_missing)\n' > "$FIXTURE_TMP/other.tl"
