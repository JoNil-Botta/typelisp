#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
GATE_FAIL_PREFIX='trusted boundary: '
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler

case ${1:-check} in
    check|--write) ;;
    *) echo 'usage: verify-trusted-boundary.sh [--write]' >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || exit 2

mkdir -p target/trusted-boundary
work=$(mktemp -d target/trusted-boundary/run.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
exe=$work/report
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) exe=$exe.exe ;; esac
"$COMPILER" build tools/trusted-boundary/report.tl --stdlib-root stdlib --stdlib-root src -o "$exe"
template=tools/trusted-boundary/report.md.in
report=docs/security-boundary.md
"$exe" "$template" "$work/generated.md"
if [ "${1:-check}" = --write ]; then
    mv "$work/generated.md" "$report"
    exit 0
fi

compare_report() {
    diff -u "$1" "$work/generated.md"
}
compare_report "$report"
"$exe" "$template" "$work/repeated.md"
cmp "$work/generated.md" "$work/repeated.md"

# Mutate copies so a failed check always leaves the working tree intact.
reject_template() {
    sed "$1" "$template" > "$work/mutation.in"
    if "$exe" "$work/mutation.in" "$work/mutation.md" > "$work/log" 2>&1; then
        echo "accepted audit mutation: $2" >&2
        exit 1
    fi
    grep -F "$2" "$work/log" >/dev/null || { cat "$work/log" >&2; exit 1; }
}
reject_template 's/|tlci-loader-bind-imports!}}/|renamed-bind-imports!}}/' 'src/tlci_loader.tl: missing declaration (define (renamed-bind-imports!'
reject_template 's/{{fn|src\/tlci_pages.tl|/{{fn|missing-audit-source.tl|/' 'missing audit input: missing-audit-source.tl'
reject_template 's/Mutation through shared references | Static reject/Mutation through shared references | Defined result/' 'stale SPEC classification Mutation through shared references'
reject_template 's/|unsafe_callable_value_launder_reject}}/|unregistered_fixture}}/' 'missing check-fail registration unregistered_fixture'
reject_template 's/{{callbacks}}/{{callbacks}}{{callbacks}}/' 'expected exactly one tlci-host-callback-table'
sed 's/\*\*Blocked\.\*\*/Audited-complete./' "$report" > "$work/overclaim.md"
if compare_report "$work/overclaim.md" > "$work/diff"; then
    echo 'accepted altered release disposition' >&2
    exit 1
fi
echo 'Trusted-boundary report is current. Disposition coverage and release evidence are incomplete.'
