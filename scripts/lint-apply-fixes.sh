#!/bin/sh
# lint-apply-fixes.sh - apply the machine-applicable fixes that
# `typelisp lint --message-format json` reports.
#
# Usage:
#   typelisp lint --message-format json <files...> > findings.ndjson
#   scripts/lint-apply-fixes.sh findings.ndjson [<path-regex>]
#
# Every machine-applicable fix whose edits stay in one file matching the
# extended regex <path-regex> (default: any path) is applied whole, by byte
# offset. A fix that overlaps one already taken in the same file is left for
# the next round: lint again and rerun until the script applies nothing, then
# run `typelisp fmt` on the changed files.
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "usage: $0 <ndjson-file> [<path-regex>]" >&2
    exit 2
fi
findings=$1
regex=${2:-}
[ -f "$findings" ] || { echo "missing findings file: $findings" >&2; exit 2; }

work=$(mktemp -d "$(dirname "$findings")/lint-apply-fixes.XXXXXX")
trap 'rm -rf "$work"' EXIT

# One line per file: its edits, last first, keeping each fix whole and
# dropping a fix that overlaps a later one already kept.
jq -c -s --arg re "$regex" '
    [ .[] | select(.kind == "diagnostic") | .fixes[]?
      | select(.applicability == "machine-applicable" and (.edits | length) > 0)
      | select([.edits[].span.path] | unique | length == 1)
      | select(.edits[0].span.path | test($re))
      | { path: .edits[0].span.path,
          start: ([.edits[].span.start.byte_offset] | min),
          end: ([.edits[].span.end.byte_offset] | max),
          edits: (.edits | sort_by(-.span.start.byte_offset)) } ]
    | group_by(.path)[]
    | { path: .[0].path,
        edits: (sort_by(-.start)
          | reduce .[] as $f ({floor: null, keep: []};
              if .floor == null or $f.end <= .floor
              then {floor: $f.start, keep: (.keep + $f.edits)}
              else . end)
          | .keep) }
' "$findings" > "$work/plan"

files=0
total=0
while IFS= read -r plan; do
    path=$(printf '%s\n' "$plan" | jq -r .path)
    count=$(printf '%s\n' "$plan" | jq '.edits | length')
    cp "$path" "$work/cur"
    i=0
    while [ "$i" -lt "$count" ]; do
        start=$(printf '%s\n' "$plan" | jq ".edits[$i].span.start.byte_offset")
        end=$(printf '%s\n' "$plan" | jq ".edits[$i].span.end.byte_offset")
        {
            head -c "$start" "$work/cur"
            printf '%s\n' "$plan" | jq -j ".edits[$i].replacement"
            tail -c "+$((end + 1))" "$work/cur"
        } > "$work/next"
        mv "$work/next" "$work/cur"
        i=$((i + 1))
    done
    cat "$work/cur" > "$path"
    echo "$path: $count edit(s)"
    files=$((files + 1))
    total=$((total + count))
done < "$work/plan"

echo "lint-apply-fixes: $total edit(s) in $files file(s)"
