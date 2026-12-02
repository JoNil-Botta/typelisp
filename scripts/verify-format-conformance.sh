#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
GATE_FAIL_PREFIX='format-conformance: '
. scripts/lib-gate.sh

MANIFEST=tests/format_conformance/manifest.tsv
FIXTURE_MARKER=tests/format_conformance/.typelisp-test-fixture
MATRIX=tests/FORMAT_CONFORMANCE.md
CASES=tests/cli/format-conformance.cases
RUNTIME=tests/format_conformance/runtime
DIAGNOSTICS=tests/diagnostics/format
PROPERTY=tests/format_conformance/property
PROPERTY_SEEDS=$PROPERTY/seeded-templates.in
PROPERTY_EXPECTED=$PROPERTY/seeded-templates.expected
WORK_ROOT=$ROOT/target/exp/format-conformance
BIN_EXT=
case "$(uname -s)" in
    Linux*) ;;
    MINGW* | MSYS* | CYGWIN*) BIN_EXT=.exe ;;
    *) fail "unsupported host" ;;
esac

isolated_cli() (
    cd "$1" || exit 1
    shift
    unset TYPELISP_STDLIB_ROOT TYPELISP_NO_PREBUILT_STDLIB
    export TYPELISP_SYSROOT=none XDG_CONFIG_HOME="$PWD" APPDATA="$PWD" NO_COLOR=1
    "$@"
)

same_bytes() {
    if ! cmp -s "$1" "$2"; then
        diff -u "$1" "$2" >&2 || :
        fail "$3"
    fi
}

# The public check command emits NDJSON. Preserve exact diagnostic identity
# and every source-local span, including the call-site frame of comptime
# diagnostics. Internal macro-definition spans depend on stdlib provenance.
diagnostic_json() {
    jq -bcesS --arg source "$1" '
        if length == 2
            and .[0].kind == "diagnostic"
            and .[0].severity == "error"
            and .[0].position_encoding == "utf-8"
            and (.[0].code | type == "string")
            and (.[0].category | type == "string")
            and .[0].primary.path == $source
            and .[1] == {"schema_version":1,"kind":"command-status","command":"check","exit_code":1}
        then .[0] | {
            schema_version, severity, code, category, message, help,
            primary, secondary: [.secondary[] | select(.span.path == $source)],
            notes, fixes
        }
        else error("expected exactly one source-located check error and a failing check status")
        end
    ' "$2"
}

execute_case() {
    compiler=$1 work=$2 fixture=$3 expected=$4 kind=$5 destination=$6 route=$7
    source=$(basename -- "$fixture")
    case "$kind" in
        runtime-success | compile-fail) ;;
        *) fail "unsupported fixture kind $kind" ;;
    esac
    case "$route" in
        source)
            [ -f "$ROOT/stdlib/format.tl" ] && [ -f "$ROOT/stdlib/io.tl" ] ||
                fail "source stdlib is missing format.tl or io.tl"
            set -- --stdlib-root "$ROOT/stdlib" ;;
        embedded) set -- ;;
        *) fail "unsupported route $route" ;;
    esac
    cp "$fixture" "$work/$source" || fail "could not stage $fixture"
    test ! -e "$work/stdlib" && test ! -L "$work/stdlib" || fail "unexpected local stdlib in $work"
    status=0
    if [ "$kind" = compile-fail ]; then
        isolated_cli "$work" "$compiler" check "$source" --no-prebuilt-stdlib \
            --message-format json "$@" > "$work/stdout" 2> "$work/stderr" || status=$?
        [ "$status" -eq 1 ] || fail "$source/$route check exit $status, expected 1"
        [ ! -s "$work/stderr" ] || fail "$source/$route check wrote stderr"
        diagnostic_json "$source" "$work/stdout" > "$work/diagnostic" ||
            fail "$source/$route invalid diagnostic transcript"
        same_bytes "$expected" "$work/diagnostic" "$source/$route diagnostic drift"
    else
        isolated_cli "$work" "$compiler" run "$source" --no-prebuilt-stdlib \
            --opt-level 0 "$@" > "$work/stdout" 2> "$work/stderr" || status=$?
        if [ "$status" -ne 0 ]; then
            cat "$work/stderr" >&2
            fail "$source/$route run exit $status, expected 0"
        fi
        case "$destination" in
            stderr) stream=stderr unused=stdout ;;
            *) stream=stdout unused=stderr ;;
        esac
        [ ! -s "$work/$unused" ] || fail "$source/$route unexpected $unused"
        same_bytes "$expected" "$work/$stream" "$source/$route $stream drift"
    fi
}

# Stage the same owner implementations used by the integration tests, this time
# as independently built libraries imported through the package manifest.
package_case() (
    compiler=$1 work=$2 fixture=$3 expected=$4 route=$5
    source_stdlib=${6:-$ROOT/stdlib}
    cd "$work"
    mkdir -p alpha/src direct/src
    cp "$ROOT/tests/integration/format_debug_owner_alpha.tl" alpha/src/lib.tl
    cp "$ROOT/tests/integration/format_arguments_owner.tl" direct/src/lib.tl
    for dep in alpha direct; do
        printf '(package (name "%s") (version "0.1.0") (kind "lib") (entry "src/lib.tl"))\n' \
            "$dep" > "$dep/typelisp.pkg"
    done
    cat > typelisp.pkg <<'PACKAGE'
(package (name "consumer") (version "0.1.0") (kind "bin") (entry "main.tl")
  (dependencies (alpha "alpha") (direct "direct")))
PACKAGE
    cp "$fixture" main.tl
    unset TYPELISP_STDLIB_ROOT TYPELISP_NO_PREBUILT_STDLIB TYPELISP_SYSROOT
    export XDG_CONFIG_HOME="$PWD" APPDATA="$PWD" NO_COLOR=1
    case "$route" in
        source-check)
            # Missing disk modules otherwise resolve from the embedded payload.
            for module in byte_buf debug format io option string; do
                [ -s "$source_stdlib/$module.tl" ] || fail "missing package source stdlib module $module.tl"
            done
            isolated_cli "$PWD" "$compiler" check --manifest-path typelisp.pkg \
                --no-prebuilt-stdlib --stdlib-root "$source_stdlib" ;;
        installed-release)
            "$compiler" inspect sysroot > sysroot.txt
            "$compiler" build --release --manifest-path typelisp.pkg
            for dep in alpha direct; do
                [ -s "$dep/target/release/$dep.tli" ] || fail "missing $dep package interface"
            done
            "target/release/consumer$BIN_EXT" > stdout 2> stderr || {
                cat stderr >&2
                fail "package consumer failed"
            }
            cat "$expected" "$expected" > expected-stdout
            same_bytes expected-stdout stdout "package materialized String or stdout replay drift"
            same_bytes "$expected" stderr "package stderr replay drift" ;;
        *) fail "unsupported package route $route" ;;
    esac
)

validate_seeds() {
    [ "$(wc -c < "$1")" -le 160 ] &&
        LC_ALL=C awk -v count="$2" '
            !/^[1-9][0-9]*$/ || length > 9 || seen[$0]++ { exit 1 }
            END { if (NR != count) exit 1 }
        ' "$1"
}

property_worker() {
    property_compiler=$1 property_work=$2 seeds_file=$3 coverage_file=$4 seed_count=$5
    validate_seeds "$seeds_file" "$seed_count" || fail "invalid property seed list"
    property_seeds=$(cat "$seeds_file")
    generator=$property_work/generator$BIN_EXT
    isolated_cli "$property_work" "$property_compiler" build "$ROOT/tools/format-conformance/properties.tl" \
        --no-prebuilt-stdlib --stdlib-root "$ROOT/stdlib" -o "$generator" \
        > "$property_work/generator.log" 2>&1 || {
        cat "$property_work/generator.log" >&2
        fail "could not build the property generator"
    }

    for pass in first repeat; do
        mkdir "$property_work/$pass"
        for seed in $property_seeds; do
            mkdir "$property_work/$pass/$seed"
        done
        (cd "$property_work/$pass" && "$generator" . $property_seeds) ||
            fail "property generation failed for $pass"
    done
    diff -ru "$property_work/first" "$property_work/repeat" ||
        fail "property regeneration drift"

    : > "$property_work/expected-labels"
    : > "$property_work/template-hashes"
    for seed in $property_seeds; do
        same_bytes "$coverage_file" "$property_work/first/$seed/coverage.tsv" \
            "seed $seed property coverage drift"
        awk -v seed="$seed" '$1 == "runtime-success" { print seed "/" $2 }' \
            "$coverage_file" >> "$property_work/expected-labels"

        # Hash only the format literals in the executable program. Seed labels
        # and argument values must not make identical templates look distinct.
        awk -v seed="$seed" '
            /^  \(emit "[0-9]+\// { selected = index($0, "(emit \"" seed "/") != 0 }
            selected && match($0, /\(format\.format "([^"\\]|\\.)*"/) {
                print substr($0, RSTART, RLENGTH)
            }
        ' "$property_work/first/valid.tl" > "$property_work/templates"
        sha256sum < "$property_work/templates" | cut -d " " -f 1 >> "$property_work/template-hashes"
    done
    tab=$(printf '\t')
    for pass in first repeat; do
        for property_route in source embedded; do
            route_work=$property_work/$pass-$property_route
            mkdir -p "$route_work"
            (execute_case "$property_compiler" "$route_work" "$property_work/$pass/valid.tl" \
                "$property_work/$pass/valid.expected" runtime-success String "$property_route")
            # The bounded positive corpus emits one label and one value per case.
            awk 'NR % 2 == 1' "$route_work/stdout" > "$route_work/labels"
            same_bytes "$property_work/expected-labels" "$route_work/labels" \
                "$pass/$property_route executed positive case labels differ"
            for seed in $property_seeds; do
                while IFS="$tab" read -r property_kind id; do
                    [ "$property_kind" = compile-fail ] || continue
                    (
                        GATE_FAIL_PREFIX="format-conformance: seed $seed/$pass "
                        execute_case "$property_compiler" "$route_work" "$property_work/$pass/$seed/$id.tl" \
                            "$ROOT/$DIAGNOSTICS/$id.expected" compile-fail none "$property_route"
                    )
                done < "$coverage_file"
            done
        done
    done
    [ "$(sort -u "$property_work/template-hashes" | wc -l)" -eq "$seed_count" ] ||
        fail "distinct seeds produced identical positive templates"
    valid_count=$(awk '$1 == "runtime-success" { count++ } END { print count }' "$coverage_file")
    reject_count=$(awk '$1 == "compile-fail" { count++ } END { print count }' "$coverage_file")
    printf 'format-conformance: %s seeds, %s valid templates and %s rejections per seed, both routes twice\n' \
        "$seed_count" "$valid_count" "$reject_count"
}

bounded_properties() {
    seconds=$1
    shift
    property_status=0
    timeout --kill-after=5s "${seconds}s" sh "$ROOT/scripts/verify-format-conformance.sh" \
        --property-worker "$@" || property_status=$?
    case "$property_status" in
        0) ;;
        124 | 137) fail "property run exceeded ${seconds}s or was killed (exit $property_status)" ;;
        *) fail "property run failed (exit $property_status)" ;;
    esac
}

# CLI transcript variants call this adapter to retain binary streams and strict
# NDJSON comparisons outside the runner's text assertions.
case "${1:-}" in
    --case)
        [ "$#" -eq 8 ] || fail "invalid CLI transcript invocation"
        shift
        execute_case "$@"
        exit 0 ;;
    --package-case)
        [ "$#" -eq 6 ] || fail "invalid package transcript invocation"
        shift
        package_case "$@"
        exit 0 ;;
    --property-case)
        [ "$#" -eq 5 ] || fail "invalid property transcript invocation"
        shift
        bounded_properties 120 "$@" 2
        exit 0 ;;
    --property-worker)
        [ "$#" -eq 6 ] || fail "invalid property worker invocation"
        shift
        property_worker "$@"
        exit 0 ;;
esac

# Only consume a compiler already on disk. CI supplies the converged compiler.
case "${TYPELISP_BIN:-}" in
    '') COMPILER="$ROOT/target/stage0/typelisp$BIN_EXT" ;;
    *) COMPILER=$TYPELISP_BIN ;;
esac
gate_compiler_absolute
gate_require_compiler

mkdir -p "$WORK_ROOT"
WORK=$(mktemp -d "$WORK_ROOT/verify.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' HUP INT TERM
VALIDATOR=$WORK/inventory$BIN_EXT
isolated_cli "$WORK" "$COMPILER" build "$ROOT/tools/format-conformance/main.tl" --no-prebuilt-stdlib \
    --stdlib-root "$ROOT/stdlib" -o "$VALIDATOR" > "$WORK/build.log" 2>&1 || {
    cat "$WORK/build.log" >&2
    fail "could not build the inventory validator"
}

# This is the canonical transcript representation for the supported inventory.
# Compare it before running, so a missing route, assertion, or case fails CI.
emit_cases() {
    cat <<'CASES_HEADER'
# Registered CLI executions for tests/FORMAT_CONFORMANCE.md.
do none
target -
opt -

case format-conformance-embedded-image
run inspect embedded:stdlib.tlci
exit 0
stderr empty
CASES_HEADER
    tab=$(printf '\t')
    tail -n +3 "$1" |
        while IFS="$tab" read -r case_id feature kind owner source expected destination route rest; do
            printf '\ncase %s\n' "$case_id"
            if [ "$kind" = property ]; then
                printf 'exec sh "{{root}}/scripts/verify-format-conformance.sh" --property-case "{{compiler}}" "{{dir}}" "{{root}}/%s" "{{root}}/%s"\n' \
                    "$source" "$expected"
            elif [ "$route" = source-check+installed-release ]; then
                printf 'source %s\neach source-check installed-release\n' "$source"
                printf 'exec sh "{{root}}/scripts/verify-format-conformance.sh" --package-case "{{compiler}}" "{{dir}}" "{{root}}/%s" "{{root}}/%s" "{{each}}"\n' \
                    "$source" "$expected"
            else
                printf 'source %s\neach source embedded\n' "$source"
                printf 'exec sh "{{root}}/scripts/verify-format-conformance.sh" --case "{{compiler}}" "{{dir}}" "{{root}}/%s" "{{root}}/%s" %s %s "{{each}}"\n' \
                    "$source" "$expected" "$kind" "$destination"
            fi
            printf 'exit 0\nstderr empty\n'
            if [ "$kind" = property ]; then
                printf 'stdout contains both routes twice\n'
            fi
        done
}

verify_inventory() (
    cd "$1" || exit 1
    for path in tests tests/format_conformance tests/diagnostics tests/cli "$RUNTIME" "$DIAGNOSTICS" "$PROPERTY"; do
        [ -d "$path" ] && [ ! -L "$path" ] || fail "missing or unsafe directory: $path"
    done
    for path in "$MANIFEST" "$MATRIX" "$CASES" "$FIXTURE_MARKER"; do
        [ -f "$path" ] && [ ! -L "$path" ] || fail "missing or unsafe file: $path"
    done

    "$VALIDATOR" "$MANIFEST" "$MATRIX" || exit 1
    LC_ALL=C awk -F '\t' 'NR > 2 { print $5; print $6 }' "$MANIFEST" > "$WORK/declared" || exit 1
    while IFS= read -r path; do
        [ -f "$path" ] && [ ! -L "$path" ] || fail "missing or unsafe fixture: $path"
    done < "$WORK/declared"
    validate_seeds "$PROPERTY_SEEDS" 2 || fail "invalid property seed list"
    printf '%s\n' "$MANIFEST" "$FIXTURE_MARKER" "$RUNTIME" "$PROPERTY" >> "$WORK/declared" || exit 1
    find tests/format_conformance "$DIAGNOSTICS" -mindepth 1 -print > "$WORK/on-disk" || exit 1
    LC_ALL=C sort "$WORK/declared" > "$WORK/declared.sorted" || exit 1
    LC_ALL=C sort "$WORK/on-disk" > "$WORK/on-disk.sorted" || exit 1
    same_bytes "$WORK/declared.sorted" "$WORK/on-disk.sorted" "missing or orphan fixture"
    emit_cases "$MANIFEST" > "$WORK/registered.cases" || exit 1
    same_bytes "$WORK/registered.cases" "$CASES" "CLI registrations disagree with the inventory"
)

expect_inventory_failure() {
    if verify_inventory "$mutant" > "$WORK/mutation.log" 2>&1; then
        fail "self-test accepted $1"
    fi
    if ! grep -Fq "$2" "$WORK/mutation.log"; then
        cat "$WORK/mutation.log" >&2
        fail "self-test rejected $1 for the wrong reason"
    fi
    cp "$MANIFEST" "$mutant/$MANIFEST"
    cp "$MATRIX" "$mutant/$MATRIX"
    cp "$CASES" "$mutant/$CASES"
}

self_test() {
    mutant=$WORK/mutant
    mkdir -p "$mutant/tests/format_conformance" "$mutant/$DIAGNOSTICS" "$mutant/tests/cli"
    cp "$MATRIX" "$mutant/$MATRIX"
    cp "$MANIFEST" "$mutant/$MANIFEST"
    cp "$CASES" "$mutant/$CASES"
    cp "$FIXTURE_MARKER" "$mutant/$FIXTURE_MARKER"
    cp -R "$RUNTIME" "$mutant/tests/format_conformance/"
    cp -R "$PROPERTY" "$mutant/tests/format_conformance/"
    cp "$DIAGNOSTICS"/* "$mutant/$DIAGNOSTICS/"
    verify_inventory "$mutant"

    sed '2s/.*/# cases: 0/' "$MANIFEST" > "$mutant/$MANIFEST"
    expect_inventory_failure stale-count "stale case count"
    sed '3s/$/	extra/' "$MANIFEST" > "$mutant/$MANIFEST"
    expect_inventory_failure extra-field "manifest row needs 12 fields"
    sed '/^format-conformance-align-center[[:space:]]/s/runtime-success/unknown-kind/' "$MANIFEST" > "$mutant/$MANIFEST"
    expect_inventory_failure unknown-kind "unsupported kind"
    sed '3s/source+embedded/source/' "$MANIFEST" > "$mutant/$MANIFEST"
    expect_inventory_failure dropped-route "unsupported route or platform"
    sed '/^format-conformance-align-center[[:space:]]/s|/runtime/|/../runtime/|' "$MANIFEST" > "$mutant/$MANIFEST"
    expect_inventory_failure traversal "noncanonical fixture path"
    sed '/^format-conformance-align-center[[:space:]]/s/green	-/approved-difference	-/' "$MANIFEST" > "$mutant/$MANIFEST"
    expect_inventory_failure unexplained-difference "missing non-equivalence rationale"
    awk 'NR == 2 { $3 += 1 } { print } NR == 3 { print }' "$MANIFEST" > "$mutant/$MANIFEST"
    awk '/^\| --- \|/ { next_is_first = 1; print; next }
         { print; if (next_is_first) { print; next_is_first = 0 } }' "$MATRIX" > "$mutant/$MATRIX"
    expect_inventory_failure duplicate-id "duplicate or out-of-order feature ID"
    sed 's/^| align-center |/| missing-feature |/' "$MATRIX" > "$mutant/$MATRIX"
    expect_inventory_failure matrix-drift "matrix and manifest disagree"
    sed 's@std/fmt/#fillalignment@std/fmt/#@' "$MATRIX" > "$mutant/$MATRIX"
    expect_inventory_failure empty-anchor "reference is incomplete"
    sed 's/^each source embedded$/each source/' "$CASES" > "$mutant/$CASES"
    expect_inventory_failure missing-cli-variant "CLI registrations disagree"

    rm "$mutant/$RUNTIME/align-center.expected"
    expect_inventory_failure missing-golden "missing or unsafe fixture"
    cp "$RUNTIME/align-center.expected" "$mutant/$RUNTIME/"
    touch "$mutant/$RUNTIME/orphan.expected"
    expect_inventory_failure orphan-golden "missing or orphan fixture"
    rm "$mutant/$RUNTIME/orphan.expected"

    printf '1729\n1729\n' > "$mutant/$PROPERTY_SEEDS"
    expect_inventory_failure duplicate-property-seed "invalid property seed list"
    cp "$PROPERTY_SEEDS" "$mutant/$PROPERTY_SEEDS"
    verify_inventory "$mutant"

    mkdir -p "$WORK/bad-output" "$WORK/bad-diagnostic"
    printf '%s' 'wrong payload' > "$WORK/bad.expected"
    if (execute_case "$COMPILER" "$WORK/bad-output" "$RUNTIME/align-center.tl" \
        "$WORK/bad.expected" runtime-success String source) > "$WORK/mutation.log" 2>&1 ||
        ! grep -Fq "stdout drift" "$WORK/mutation.log"; then
        cat "$WORK/mutation.log" >&2
        fail "self-test did not catch changed runtime bytes"
    fi
    sed 's/E0505/E0000/' "$DIAGNOSTICS/unmatched-open.expected" > "$WORK/bad.expected"
    if (execute_case "$COMPILER" "$WORK/bad-diagnostic" "$DIAGNOSTICS/unmatched-open.tl" \
        "$WORK/bad.expected" compile-fail none source) > "$WORK/mutation.log" 2>&1 ||
        ! grep -Fq "diagnostic drift" "$WORK/mutation.log"; then
        cat "$WORK/mutation.log" >&2
        fail "self-test did not catch changed diagnostic"
    fi
    mkdir -p "$WORK/package-missing-debug" "$WORK/package-stdlib"
    cp "$ROOT"/stdlib/*.tl "$WORK/package-stdlib/"
    rm "$WORK/package-stdlib/debug.tl"
    if package_case "$COMPILER" "$WORK/package-missing-debug" "$ROOT/$RUNTIME/package-owner.tl" \
        "$ROOT/$RUNTIME/package-owner.expected" source-check "$WORK/package-stdlib" > "$WORK/mutation.log" 2>&1 ||
        ! grep -Fxq "format-conformance: missing package source stdlib module debug.tl" "$WORK/mutation.log"; then
        cat "$WORK/mutation.log" >&2
        fail "self-test did not reject the missing disk debug module"
    fi
    echo "format-conformance: 16 fail-closed checks passed"
}

verify_inventory "$ROOT"
mode=
if [ "$#" -gt 0 ]; then mode=$1; fi
case "$mode" in
    --inventory-only) [ "$#" -eq 1 ] || fail "unexpected arguments" ;;
    --self-test) [ "$#" -eq 1 ] || fail "unexpected arguments"; self_test ;;
    --property-sweep)
        [ "$#" -eq 1 ] || fail "unexpected arguments"
        mkdir "$WORK/sweep"
        seq 1001 1016 > "$WORK/sweep.seeds"
        bounded_properties 360 "$COMPILER" "$WORK/sweep" "$WORK/sweep.seeds" "$ROOT/$PROPERTY_EXPECTED" 16 ;;
    '')
        [ "$#" -eq 0 ] || fail "unexpected arguments"
        self_test
        TYPELISP_BIN="$COMPILER" CODEGEN_CASES_WORKDIR="$WORK/cli" \
            scripts/verify-codegen-cases.sh "$CASES" ;;
    *) fail "usage: scripts/verify-format-conformance.sh [--inventory-only | --self-test | --property-sweep]" ;;
esac
