#!/usr/bin/env sh
set -eu

# verify-compile-profile.sh - smoke compile-profile detail output.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
configure_toolchain

GATE_FAIL_PREFIX='FAIL: '
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler

WORKDIR="$ROOT/target/compile-profile-verify/$NL_HOST_OS"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
. "$ROOT/scripts/lib-fixture-inventory.sh"
fixture_inventory_load tests/fixtures/profile-import-order.fixtures.cases "$WORKDIR/import-order.tsv"
TAB=$(printf '\t')

PROFILE_ASM="$WORKDIR/typelisp-profile.s"
PROFILE_OBJ="$WORKDIR/typelisp-profile.$NL_OBJ_EXT"
PROFILE_BIN="$WORKDIR/typelisp-profile$NL_BIN_EXT"
SURFACE_HYDRATED_ASM="$WORKDIR/surface-hydrated.s"
SURFACE_HYDRATED_STDOUT="$WORKDIR/surface-hydrated.stdout"
SURFACE_HYDRATED_STDERR="$WORKDIR/surface-hydrated.stderr"
SURFACE_SOURCE_ASM="$WORKDIR/surface-source.s"
SURFACE_SOURCE_STDOUT="$WORKDIR/surface-source.stdout"
SURFACE_SOURCE_STDERR="$WORKDIR/surface-source.stderr"
SUMMARY_ASM="$WORKDIR/typelisp-summary.s"
SUMMARY_OBJ="$WORKDIR/typelisp-summary.$NL_OBJ_EXT"
SUMMARY_BIN="$WORKDIR/typelisp-summary$NL_BIN_EXT"
SUMMARY_BUILD_STDOUT="$WORKDIR/summary-build.stdout"
SUMMARY_BUILD_STDERR="$WORKDIR/summary-build.stderr"
SUMMARY_CHECK_STDOUT="$WORKDIR/summary-check.stdout"
SUMMARY_CHECK_STDERR="$WORKDIR/summary-check.stderr"
SUMMARY_OUTPUT_ASM="$WORKDIR/summary-output.s"
NORMAL_CHECK_STDOUT="$WORKDIR/normal-check.stdout"
NORMAL_CHECK_STDERR="$WORKDIR/normal-check.stderr"
NORMAL_OUTPUT_ASM="$WORKDIR/normal-output.s"
DETACH_NOCHANGE_ASM="$WORKDIR/macro-detach-nochange.s"
DETACH_NOCHANGE_STDOUT="$WORKDIR/macro-detach-nochange.stdout"
DETACH_NOCHANGE_STDERR="$WORKDIR/macro-detach-nochange.stderr"
DETACH_CHANGED_ASM="$WORKDIR/macro-detach-changed.s"
DETACH_CHANGED_STDOUT="$WORKDIR/macro-detach-changed.stdout"
DETACH_CHANGED_STDERR="$WORKDIR/macro-detach-changed.stderr"
PEAK_RESET_STDOUT="$WORKDIR/profile-peak-reset.stdout"
PEAK_RESET_STDERR="$WORKDIR/profile-peak-reset.stderr"
NESTED_CHILD_STDOUT="$WORKDIR/profile-nested-child.stdout"
NESTED_CHILD_STDERR="$WORKDIR/profile-nested-child.stderr"
REPL_TOTAL_INPUT="$WORKDIR/profile-repl-total.in"
REPL_TOTAL_STDOUT="$WORKDIR/profile-repl-total.stdout"
REPL_TOTAL_STDERR="$WORKDIR/profile-repl-total.stderr"
BUILD_STDOUT="$WORKDIR/profile-build.stdout"
BUILD_STDERR="$WORKDIR/profile-build.stderr"
CHECK_STDOUT="$WORKDIR/profile-check.stdout"
CHECK_STDERR="$WORKDIR/profile-check.stderr"
COMPTIME_HOST_SMOKE_STDOUT="$WORKDIR/comptime-host-smoke.stdout"
COMPTIME_HOST_SMOKE_STDERR="$WORKDIR/comptime-host-smoke.stderr"
COMPTIME_HOST_SMOKE_ASM="$WORKDIR/comptime-host-smoke.s"
COMPTIME_HOST_SMOKE_OBJ="$WORKDIR/comptime-host-smoke.$NL_OBJ_EXT"
COMPTIME_HOST_SMOKE_BIN="$WORKDIR/comptime-host-smoke$NL_BIN_EXT"
BUILD_CLI_TEST_STDOUT="$WORKDIR/profile-build-cli-test.stdout"
BUILD_CLI_TEST_STDERR="$WORKDIR/profile-build-cli-test.stderr"
STDLIB_TLCI_DIR="$WORKDIR/stdlib-tlci-dispatch"
STDLIB_TLCI_EMBEDDED_ASM="$STDLIB_TLCI_DIR/embedded.s"
STDLIB_TLCI_EMBEDDED_STDOUT="$STDLIB_TLCI_DIR/embedded.stdout"
STDLIB_TLCI_EMBEDDED_STDERR="$STDLIB_TLCI_DIR/embedded.stderr"
STDLIB_TLCI_SOURCE_ASM="$STDLIB_TLCI_DIR/source.s"
STDLIB_TLCI_SOURCE_STDOUT="$STDLIB_TLCI_DIR/source.stdout"
STDLIB_TLCI_SOURCE_STDERR="$STDLIB_TLCI_DIR/source.stderr"
VECTOR_CORE_STDOUT="$WORKDIR/profile-vector-core.stdout"
VECTOR_CORE_STDERR="$WORKDIR/profile-vector-core.stderr"
VECTOR_FULL_STDOUT="$WORKDIR/profile-vector-full.stdout"
VECTOR_FULL_STDERR="$WORKDIR/profile-vector-full.stderr"
POOL_PREPARE_STDOUT="$WORKDIR/profile-macro-pool-prepare.stdout"
POOL_PREPARE_STDERR="$WORKDIR/profile-macro-pool-prepare.stderr"
MODULE_VIEW_ASM="$WORKDIR/profile-module-view-release.s"
MODULE_VIEW_STDOUT="$WORKDIR/profile-module-view-release.stdout"
MODULE_VIEW_STDERR="$WORKDIR/profile-module-view-release.stderr"
VECTOR_ONE_ASM="$WORKDIR/profile-vector-one.s"
VECTOR_ONE_STDOUT="$WORKDIR/profile-vector-one.stdout"
VECTOR_ONE_STDERR="$WORKDIR/profile-vector-one.stderr"
VECTOR_FIVE_ASM="$WORKDIR/profile-vector-five.s"
VECTOR_FIVE_STDOUT="$WORKDIR/profile-vector-five.stdout"
VECTOR_FIVE_STDERR="$WORKDIR/profile-vector-five.stderr"
VECTOR_STRUCT_ASM="$WORKDIR/profile-vector-struct-full.s"
VECTOR_STRUCT_STDOUT="$WORKDIR/profile-vector-struct-full.stdout"
VECTOR_STRUCT_STDERR="$WORKDIR/profile-vector-struct-full.stderr"
GEN_IMPORT_STDOUT="$WORKDIR/profile-generated-import.stdout"
GEN_IMPORT_STDERR="$WORKDIR/profile-generated-import.stderr"
CTFE_SPLICE_STDOUT="$WORKDIR/profile-ctfe-splice.stdout"
CTFE_SPLICE_STDERR="$WORKDIR/profile-ctfe-splice.stderr"
RESULT_IMPORT_STDOUT="$WORKDIR/profile-result-import.stdout"
RESULT_IMPORT_STDERR="$WORKDIR/profile-result-import.stderr"
CROSS_SINGLE_STDOUT="$WORKDIR/profile-cross-single.stdout"
CROSS_SINGLE_STDERR="$WORKDIR/profile-cross-single.stderr"
GEN_IMPORT_INERT_STDOUT="$WORKDIR/profile-generated-import-inert.stdout"
GEN_IMPORT_INERT_STDERR="$WORKDIR/profile-generated-import-inert.stderr"
REPLAY_STDOUT="$WORKDIR/profile-generated-replay.stdout"
REPLAY_STDERR="$WORKDIR/profile-generated-replay.stderr"
LAYOUT_STDOUT="$WORKDIR/profile-layout.stdout"
LAYOUT_STDERR="$WORKDIR/profile-layout.stderr"
CONCAT_ASM="$WORKDIR/profile-string-concat.s"
CONCAT_STDOUT="$WORKDIR/profile-string-concat.stdout"
CONCAT_STDERR="$WORKDIR/profile-string-concat.stderr"
SPECIALIZATION_ASM="$WORKDIR/profile-specialization.s"
SPECIALIZATION_STDOUT="$WORKDIR/profile-specialization.stdout"
SPECIALIZATION_STDERR="$WORKDIR/profile-specialization.stderr"
OPT_ASM="$WORKDIR/profile-opt.s"
OPT_STDOUT="$WORKDIR/profile-opt.stdout"
OPT_STDERR="$WORKDIR/profile-opt.stderr"
SELFHOST_ASM="$WORKDIR/profile-selfhost.s"
SELFHOST_STDOUT="$WORKDIR/profile-selfhost.stdout"
SELFHOST_STDERR="$WORKDIR/profile-selfhost.stderr"
BATCH_LIST="$WORKDIR/profile-batch.txt"
BATCH_STDOUT="$WORKDIR/profile-batch.stdout"
BATCH_STDERR="$WORKDIR/profile-batch.stderr"
BATCH_ARITH="$WORKDIR/profile-batch-arithmetic.s"
BATCH_FUNCTIONS="$WORKDIR/profile-batch-functions.s"
BATCH_SINGLE_ARITH="$WORKDIR/profile-single-arithmetic.s"
BATCH_SINGLE_FUNCTIONS="$WORKDIR/profile-single-functions.s"
BATCH_SINGLE_STDOUT="$WORKDIR/profile-single.stdout"
BATCH_SINGLE_STDERR="$WORKDIR/profile-single.stderr"
NORMAL_BATCH_LIST="$WORKDIR/normal-batch.txt"
NORMAL_BATCH_STDOUT="$WORKDIR/normal-batch.stdout"
NORMAL_BATCH_STDERR="$WORKDIR/normal-batch.stderr"
NORMAL_BATCH_ARITH="$WORKDIR/normal-batch-arithmetic.s"
NORMAL_BATCH_FUNCTIONS="$WORKDIR/normal-batch-functions.s"
WINDOWS_MEMORY_DIR="$WORKDIR/windows-memory"
FAILED_BATCH_LIST="$WORKDIR/failed-batch.txt"
FAILED_BATCH_STDOUT="$WORKDIR/failed-batch.stdout"
FAILED_BATCH_STDERR="$WORKDIR/failed-batch.stderr"
FAILED_BATCH_FIRST="$WORKDIR/failed-batch-first.s"
FAILED_BATCH_SECOND="$WORKDIR/missing/failed-batch-second.s"

batch_path() {
    if [ "$NL_HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
    else
        printf '%s\n' "$1"
    fi
}

show_failure_logs() {
    _stdout=$1
    _stderr=$2
    echo "stdout:" >&2
    sed 's/^/  /' "$_stdout" >&2 || true
    echo "stderr:" >&2
    sed 's/^/  /' "$_stderr" >&2 || true
}

# run_logged STDOUT STDERR MESSAGE COMMAND...: run COMMAND with its streams in
# STDOUT and STDERR; a failure shows both and fails with MESSAGE.
run_logged() {
    _rl_out=$1
    _rl_err=$2
    _rl_msg=$3
    shift 3
    if ! run_tracked "$@" > "$_rl_out" 2> "$_rl_err"; then
        show_failure_logs "$_rl_out" "$_rl_err"
        fail "$_rl_msg"
    fi
}

# profile_rows STDOUT STDERR [FILE] < ROWS: check FILE (default STDERR), a
# profile-enabled compiler's stderr, against one expectation per row; rows
# starting with `#` are comments. On failure show STDOUT and STDERR.
#   has TEXT | lacks TEXT          some line contains TEXT | no line does
#   lines N TEXT | lines<= N TEXT  exactly | at most N lines contain TEXT
#   c NAME OP N | l NAME OP N      the value (c) or live-delta (l) field of the
#                                  `compile-profile|NAME|...` rows: `=` and
#                                  `>=` hold for some row, `<=` for the first
#                                  row, `all=` for every row (at least one)
#   sum NAME = TERM + TERM...      the first NAME row's value equals the sum
#                                  of TERMs: counter names (their first row's
#                                  value) or integers; a missing counter fails
profile_rows() {
    _pr_file=${PROFILE_ROWS_FILE:-$WORKDIR/profile-rows.txt}
    cat > "$_pr_file"
    if ! awk -F'|' -v rows="$_pr_file" '
        BEGIN {
            while ((getline line < rows) > 0) {
                if (line ~ /^[[:space:]]*(#|$)/) continue
                nw = split(line, w, " ")
                spec[++n] = line
                kind[n] = w[1]
                if (w[1] == "has" || w[1] == "lacks") {
                    text[n] = substr(line, length(w[1]) + 2)
                } else if (w[1] == "lines" || w[1] == "lines<=") {
                    want[n] = w[2] + 0
                    text[n] = substr(line, length(w[1]) + length(w[2]) + 3)
                } else if (w[1] == "c" || w[1] == "l") {
                    name[n] = w[2]
                    op[n] = w[3]
                    want[n] = w[4] + 0
                } else if (w[1] == "sum" && w[3] == "=") {
                    terms[n] = w[2]
                    for (j = 4; j <= nw; j += 2) terms[n] = terms[n] " " w[j]
                    for (j = 2; j <= nw; j += 2) if (w[j] !~ /^-?[0-9]+$/) named[w[j]] = 1
                } else {
                    print "malformed profile row: " line > "/dev/stderr"
                    failed = 1
                }
            }
        }
        $1 == "compile-profile" && ($2 in named) && !($2 in value) { value[$2] = $3 + 0 }
        {
            for (i = 1; i <= n; i++) {
                if (kind[i] == "sum") continue
                if (kind[i] == "c" || kind[i] == "l") {
                    if ($1 != "compile-profile" || $2 != name[i]) continue
                    v = (kind[i] == "c" ? $3 : $5) + 0
                    if (!seen[i]++) first[i] = v
                    if (v == want[i]) eq[i] = 1
                    if (v >= want[i]) ge[i] = 1
                    if (v != want[i]) ne[i] = 1
                } else if (index($0, text[i])) {
                    hits[i]++
                }
            }
        }
        END {
            for (i = 1; i <= n; i++) {
                if (kind[i] == "has") ok = hits[i] > 0
                else if (kind[i] == "lacks") ok = hits[i] == 0
                else if (kind[i] == "lines") ok = hits[i] + 0 == want[i]
                else if (kind[i] == "lines<=") ok = hits[i] + 0 <= want[i]
                else if (kind[i] == "sum") {
                    nt = split(terms[i], t, " ")
                    ok = 1
                    total = 0
                    for (j = 1; j <= nt; j++) {
                        if (t[j] ~ /^-?[0-9]+$/) v = t[j] + 0
                        else if (t[j] in value) v = value[t[j]]
                        else { ok = 0; v = 0 }
                        if (j == 1) lhs = v; else total += v
                    }
                    ok = ok && lhs == total
                } else if (op[i] == "=") ok = eq[i]
                else if (op[i] == ">=") ok = ge[i]
                else if (op[i] == "<=") ok = seen[i] && first[i] <= want[i]
                else if (op[i] == "all=") ok = seen[i] && !ne[i]
                else ok = 0
                if (!ok) {
                    print "profile row failed: " spec[i] > "/dev/stderr"
                    failed = 1
                }
            }
            exit failed ? 1 : 0
        }
    ' "${3:-$2}"; then
        show_failure_logs "$1" "$2"
        fail "compile-profile expectations failed for ${3:-$2}"
    fi
}

profile_counter_value_in() {
    _file=$1
    _phase=$2
    awk -F'|' -v phase="$_phase" '
        $1 == "compile-profile" && $2 == phase {
            print $3 + 0
            found = 1
            exit
        }
        END { if (!found) exit 1 }
    ' "$_file"
}

profile_live_counter_value_in() {
    _file=$1
    _phase=$2
    awk -F'|' -v phase="$_phase" '
        $1 == "compile-profile" && $2 == phase {
            print $5 + 0
            found = 1
            exit
        }
        END { if (!found) exit 1 }
    ' "$_file"
}

assert_intern_storage_schema_in() {
    _iss_file=$1
    _iss_stdout=$2
    _iss_stderr=$3
    if ! awk -F'|' '
        BEGIN {
            count = split("intern.records.source_live intern.records.source_capacity intern.records.generated_live intern.records.generated_capacity intern.records.source_resizes intern.records.generated_resizes intern.records.reserved_bytes intern.source_map.live intern.source_map.capacity intern.source_map.probes_total intern.source_map.probe_max intern.source_map.resizes intern.source_map.reserved_bytes intern.canonical_map.live intern.canonical_map.capacity intern.canonical_map.probes_total intern.canonical_map.probe_max intern.canonical_map.resizes intern.canonical_map.reserved_bytes", expected, " ")
        }
        $1 == "compile-profile" &&
            ($2 ~ /^intern\.records\./ ||
             $2 ~ /^intern\.source_map\./ ||
             $2 ~ /^intern\.canonical_map\./) {
            seen++
            if (seen > count || $2 != expected[seen] || NF != 6 ||
                $3 !~ /^[0-9]+$/ || $4 != 0 || $5 != 0 || $6 != 0) {
                bad = 1
            }
            value[$2] = $3 + 0
        }
        END {
            if (seen != count || bad) exit 1
            source_live = value["intern.records.source_live"]
            generated_live = value["intern.records.generated_live"]
            source_map_live = value["intern.source_map.live"]
            canonical_map_live = value["intern.canonical_map.live"]
            if (source_live <= 0 || generated_live < canonical_map_live || source_live != source_map_live) exit 1
            source_cap = value["intern.records.source_capacity"]
            gen_cap = value["intern.records.generated_capacity"]
            source_resizes = value["intern.records.source_resizes"]
            gen_resizes = value["intern.records.generated_resizes"]
            source_map_cap = value["intern.source_map.capacity"]
            canonical_map_cap = value["intern.canonical_map.capacity"]
            source_map_resizes = value["intern.source_map.resizes"]
            canonical_map_resizes = value["intern.canonical_map.resizes"]
            if (source_cap < source_live || source_cap < 4096 || source_cap > 262144) exit 1
            p = 4096; while (p < source_cap) p *= 2; if (p != source_cap) exit 1
            if (source_cap > 4096 ? source_resizes <= 0 : source_resizes != 0) exit 1
            if (generated_live == 0) {
                if (gen_cap != 0 && (gen_cap < 1024 || gen_cap > 262144 || (gen_cap % 1024) != 0)) exit 1
            } else {
                if (gen_cap < generated_live || gen_cap <= 0 || gen_cap > 262144 || (gen_cap % 1024) != 0) exit 1
            }
            if (gen_cap > 1024 ? gen_resizes <= 0 : gen_resizes != 0) exit 1
            if (source_map_cap < source_map_live || source_map_cap < 8192 || source_map_cap > 262144) exit 1
            p = 8192; while (p < source_map_cap) p *= 2; if (p != source_map_cap) exit 1
            if (source_map_cap > 8192 ? source_map_resizes <= 0 : source_map_resizes != 0) exit 1
            if (canonical_map_live == 0 && canonical_map_cap == 0) {
                if (canonical_map_resizes != 0 || value["intern.canonical_map.reserved_bytes"] != 0) exit 1
            } else {
                if (canonical_map_cap < canonical_map_live || canonical_map_cap < 512 || canonical_map_cap > 262144) exit 1
                p = 512; while (p < canonical_map_cap) p *= 2; if (p != canonical_map_cap) exit 1
                if (canonical_map_cap > 512 ? canonical_map_resizes <= 0 : canonical_map_resizes != 0) exit 1
                if (value["intern.canonical_map.reserved_bytes"] <= 0) exit 1
            }
            if (value["intern.records.reserved_bytes"] <= 0 || value["intern.source_map.reserved_bytes"] <= 0) exit 1
            if (value["intern.source_map.probes_total"] < value["intern.source_map.probe_max"] || value["intern.canonical_map.probes_total"] < value["intern.canonical_map.probe_max"]) exit 1
        }
    ' "$_iss_file"; then
        show_failure_logs "$_iss_stdout" "$_iss_stderr"
        fail "intern storage profile schema/order/accounting mismatch"
    fi
}

# The lifetime ledger is deliberately machine-readable and deterministic: one
# schema row, a fixed owner order at each boundary, and exact reconciliation of
# exclusive owners plus the explicit remainder. Input bytes are payload detail
# inside frontend-read-parse, so they never participate in the exclusive sum.
lifetime_ledger_valid() {
    awk -F'|' '
        BEGIN {
            expected_text = "load.complete|total|boundary-total load.complete|input-bytes|payload-detail load.complete|frontend-read-parse|transfer load.complete|token-storage|scan-scratch load.complete|reader-origin-storage|transfer load.complete|parsed-source-base|transfer load.complete|parsed-expr-pool|transfer load.complete|parsed-type-pool|transfer load.complete|loader-session-surface|session load.complete|intern-storage|session load.complete|embedded-tlci-cache|process load.complete|remainder|unattributed load.handoff|total|boundary-total load.handoff|input-bytes|payload-detail load.handoff|frontend-read-parse|transfer load.handoff|token-storage|scan-scratch load.handoff|reader-origin-storage|transfer load.handoff|parsed-source-base|transfer load.handoff|parsed-expr-pool|transfer load.handoff|parsed-type-pool|transfer load.handoff|loader-session-surface|session load.handoff|intern-storage|session load.handoff|embedded-tlci-cache|process load.handoff|remainder|unattributed macro.pre-detach|total|boundary-total macro.pre-detach|macro-enclosing|session macro.pre-detach|macro-job-registry-cache|session macro.pre-detach|intern-storage|session macro.pre-detach|scoped-env-index|cache macro.pre-detach|reader-node-pool|transfer macro.pre-detach|module-decl-index|cache macro.pre-detach|output-pool-base|lower-handoff macro.pre-detach|output-expr-pool|lower-handoff macro.pre-detach|output-type-pool|lower-handoff macro.pre-detach|live-symbols-registry|macro-live macro.pre-detach|retired-symbols-registry|retired macro.pre-detach|expansion-pool|scratch macro.pre-detach|active-generation-pools|scratch macro.pre-detach|retired-generation-pools|retired macro.pre-detach|embedded-tlci-cache|process macro.pre-detach|remainder|unattributed macro.lower-handoff|total|boundary-total macro.lower-handoff|macro-enclosing|session macro.lower-handoff|macro-job-registry-cache|session macro.lower-handoff|intern-storage|session macro.lower-handoff|scoped-env-index|cache macro.lower-handoff|reader-node-pool|transfer macro.lower-handoff|module-decl-index|cache macro.lower-handoff|output-pool-base|lower-handoff macro.lower-handoff|output-expr-pool|lower-handoff macro.lower-handoff|output-type-pool|lower-handoff macro.lower-handoff|live-symbols-registry|macro-live macro.lower-handoff|retired-symbols-registry|retired macro.lower-handoff|expansion-pool|scratch macro.lower-handoff|active-generation-pools|scratch macro.lower-handoff|retired-generation-pools|retired macro.lower-handoff|embedded-tlci-cache|process macro.lower-handoff|remainder|unattributed"
            expected_count = split(expected_text, expected, " ")
        }
        $1 == "compile-profile-lifetime" && $2 == "boundary" {
            header++
            if ($0 != "compile-profile-lifetime|boundary|owner|lifetime|cumulative_alloc_bytes|retained_live_bytes|peak_delta_bytes") bad = 1
            next
        }
        $1 == "compile-profile-lifetime" {
            row++
            key = $2 "|" $3 "|" $4
            if (row > expected_count || key != expected[row] || NF != 7) bad = 1
            if ($5 !~ /^[0-9]+$/ || $6 !~ /^-?[0-9]+$/ || $7 !~ /^[0-9]+$/) bad = 1
            # Exclusive owner growth cannot be negative or exceed the live
            # boundary snapshot; signed syntax remains accepted for diagnostics.
            if ($6 < 0) bad = 1
            boundary = $2
            if (!(boundary in cumulative)) {
                cumulative[boundary] = $5
                peak[boundary] = $7
            } else if ($5 != cumulative[boundary] || $7 != peak[boundary]) {
                bad = 1
            }
            if ($3 == "total") total[boundary] = $6 + 0
            else if ($3 == "remainder") remainder[boundary] = $6 + 0
            else if ($4 != "payload-detail") owners[boundary] += $6
            value[boundary "|" $3] = $6 + 0
        }
        END {
            if (header != 1 || row != expected_count || bad) exit 1
            count = split("load.complete load.handoff macro.pre-detach macro.lower-handoff", boundaries, " ")
            for (i = 1; i <= count; i++) {
                boundary = boundaries[i]
                if (total[boundary] <= 0 || owners[boundary] + remainder[boundary] != total[boundary]) exit 1
                # Check exclusive owner coverage independently at each boundary.
                if (owners[boundary] * 100 < total[boundary] * 95) exit 1
            }
            if (value["load.handoff|token-storage"] != 0) exit 1
            if (value["macro.pre-detach|retired-symbols-registry"] != 0) exit 1
            if (value["macro.lower-handoff|live-symbols-registry"] != 0 || value["macro.lower-handoff|retired-symbols-registry"] != 0 || value["macro.lower-handoff|expansion-pool"] != 0 || value["macro.lower-handoff|active-generation-pools"] != 0 || value["macro.lower-handoff|retired-generation-pools"] != 0) exit 1
        }
    ' "$1"
}

assert_lifetime_ledger_in() {
    if ! lifetime_ledger_valid "$1"; then
        show_failure_logs "$2" "$3"
        fail "compile lifetime ledger schema/order/accounting mismatch"
    fi
}

# Corrupt the real passing ledger, preserving its schema and exact sum when
# testing coverage. The same checker must reject unowned cache/other bytes,
# duplicate attribution beyond the boundary snapshot, and reconciliation drift.
assert_lifetime_ledger_controls() {
    _llc_input=$1
    for _llc_control in cache-unattributed other-unattributed cache-over-snapshot other-over-snapshot cache-negative-snapshot reconciliation; do
        _llc_output="$WORKDIR/lifetime-ledger-$_llc_control.control"
        awk -F'|' -v OFS='|' -v control="$_llc_control" '
            $1 == "compile-profile-lifetime" && $2 == "macro.pre-detach" {
                if ($3 == "total") total = $6 + 0
                owner = control ~ /^cache-/ ? "embedded-tlci-cache" : "macro-job-registry-cache"
                if ($3 == owner && control ~ /unattributed$/) { moved = $6; $6 = 0 }
                if ($3 == owner && control ~ /over-snapshot$/) { moved = total + 1; $6 += moved }
                if ($3 == owner && control ~ /negative-snapshot$/) { moved = $6 + 1; $6 = -1 }
                if ($3 == "remainder") {
                    if (control ~ /unattributed$/) $6 += moved
                    if (control ~ /over-snapshot$/) $6 -= moved
                    if (control ~ /negative-snapshot$/) $6 += moved
                    if (control == "reconciliation") $6++
                }
            }
            { print }
        ' "$_llc_input" > "$_llc_output"
        if lifetime_ledger_valid "$_llc_output"; then
            fail "compile lifetime ledger accepted planted $_llc_control control"
        fi
    done
}

# Every intermediate segmented-program flatten must name one of the two
# documented conservative reasons. Successful expansion then publishes the
# ordinary flat program exactly once at the walk boundary.
assert_segmented_program_view_in() {
    profile_rows "$2" "$3" "$1" <<'ROWS'
sum typecheck.macro.walk_segment_fallback_flattens = typecheck.macro.walk_segment_fallback_alias_flattens + typecheck.macro.walk_segment_fallback_file_flattens
sum typecheck.macro.walk_segment_final_flattens = 1
ROWS
}

# Fired self time excludes the union of nested hygiene and produced-node rewalk
# intervals. Exercise that arithmetic on the small cross-platform fixture as
# well as the Windows-only allocation census below. Windows intentionally has
# no fine-grained elapsed clock, so all three timer rows remain zero there.
assert_fired_decl_timing_in() {
    _fdt_file=$1
    _fdt_stdout=$2
    _fdt_stderr=$3

    _fdt_fire_us=$(profile_counter_value_in "$_fdt_file" "typecheck.macro.walk_decl_fire_us") &&
        _fdt_fire_count=$(profile_counter_value_in "$_fdt_file" "typecheck.macro.walk_decl_fire_count") &&
        _fdt_self_us=$(profile_counter_value_in "$_fdt_file" "typecheck.macro.walk_decl_fire_self_us") &&
        _fdt_nested_us=$(profile_counter_value_in "$_fdt_file" "typecheck.macro.walk_decl_fire_nested_us") &&
        _fdt_attributed_calls=$(profile_counter_value_in "$_fdt_file" "typecheck.macro.walk_decl_fire_attributed_calls") || {
        show_failure_logs "$_fdt_stdout" "$_fdt_stderr"
        fail "missing fired-declaration timing counter"
    }

    [ "$_fdt_attributed_calls" -eq "$_fdt_fire_count" ] || {
        show_failure_logs "$_fdt_stdout" "$_fdt_stderr"
        fail "fired-declaration attribution lost calls: fire=$_fdt_fire_count attributed=$_fdt_attributed_calls"
    }
    _fdt_timed=$((_fdt_self_us + _fdt_nested_us))
    _fdt_delta=$((_fdt_fire_us - _fdt_timed))
    if [ "$_fdt_delta" -lt 0 ]; then
        _fdt_delta=$((-_fdt_delta))
    fi
    [ "$_fdt_delta" -le 2 ] || {
        show_failure_logs "$_fdt_stdout" "$_fdt_stderr"
        fail "fired-declaration exclusive time double-counted nested lanes: total=$_fdt_fire_us self=$_fdt_self_us nested=$_fdt_nested_us"
    }
    if [ "$NL_HOST_OS" = windows ]; then
        [ "$_fdt_fire_us" -eq 0 ] &&
            [ "$_fdt_self_us" -eq 0 ] &&
            [ "$_fdt_nested_us" -eq 0 ] || {
            show_failure_logs "$_fdt_stdout" "$_fdt_stderr"
            fail "Windows fired-declaration timers must remain intentionally zero"
        }
    fi
}

# Fired-declaration ownership is measured at three independent boundaries: the
# exhaustive returned-graph copy, the reclaimable declaration generation, and
# the remainder committed during expansion / after copy-out. Keep the arithmetic
# exact while bounding the final allocator-granularity remainder.
assert_fired_decl_attribution_in() {
    _fda_file=$1
    _fda_stdout=$2
    _fda_stderr=$3

    assert_fired_decl_timing_in "$_fda_file" "$_fda_stdout" "$_fda_stderr"
    _fda_walk_decl_fire_live_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_live_bytes") &&
        _fda_walk_decl_fire_survivor_alloc_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_survivor_alloc_bytes") &&
        _fda_walk_decl_fire_survivor_live_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_survivor_live_bytes") &&
        _fda_walk_decl_fire_survivor_pool_node_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_survivor_pool_node_bytes") &&
        _fda_walk_decl_fire_survivor_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_survivor_bytes") &&
        _fda_walk_decl_fire_superseded_alloc_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_superseded_alloc_bytes") &&
        _fda_walk_decl_fire_superseded_released_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_superseded_released_bytes") &&
        _fda_walk_decl_fire_nonoutput_live_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_nonoutput_live_bytes") &&
        _fda_walk_decl_fire_residual_live_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_residual_live_bytes") &&
        _fda_walk_decl_fire_residual_committed_live_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_residual_committed_live_bytes") &&
        _fda_walk_decl_fire_residual_post_boundary_live_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_residual_post_boundary_live_bytes") &&
        _fda_walk_decl_fire_residual_unattributed_live_bytes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_residual_unattributed_live_bytes") &&
        _fda_walk_decl_fire_source_shared_expr_refs=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_source_shared_expr_refs") &&
        _fda_walk_decl_fire_source_shared_type_refs=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_source_shared_type_refs") &&
        _fda_walk_decl_fire_survivor_expr_nodes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_survivor_expr_nodes") &&
        _fda_walk_decl_fire_survivor_type_nodes=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_fire_survivor_type_nodes") &&
        _fda_walk_decl_generation_rotations=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_generation_rotations") || {
        show_failure_logs "$_fda_stdout" "$_fda_stderr"
        fail "missing fired-declaration attribution counter"
    }

    [ "$_fda_walk_decl_fire_survivor_alloc_bytes" -gt 0 ] &&
        [ "$_fda_walk_decl_fire_survivor_live_bytes" -gt 0 ] &&
        [ "$_fda_walk_decl_fire_survivor_pool_node_bytes" -gt 0 ] &&
        [ "$_fda_walk_decl_fire_survivor_bytes" -gt "$_fda_walk_decl_fire_survivor_alloc_bytes" ] &&
        [ "$_fda_walk_decl_fire_superseded_alloc_bytes" -gt 0 ] &&
        [ "$_fda_walk_decl_fire_superseded_released_bytes" -gt 0 ] &&
        [ "$_fda_walk_decl_fire_source_shared_expr_refs" -gt 0 ] &&
        [ "$_fda_walk_decl_fire_source_shared_type_refs" -gt 0 ] &&
        [ "$_fda_walk_decl_fire_survivor_expr_nodes" -gt 0 ] &&
        [ "$_fda_walk_decl_fire_survivor_type_nodes" -gt 0 ] &&
        [ "$_fda_walk_decl_generation_rotations" -gt 0 ] || {
        show_failure_logs "$_fda_stdout" "$_fda_stderr"
        fail "fired-declaration survivor/non-output counters did not exercise the selfhost graph"
    }

    _fda_reconciled=$((
        _fda_walk_decl_fire_survivor_live_bytes +
        _fda_walk_decl_fire_nonoutput_live_bytes +
        _fda_walk_decl_fire_residual_live_bytes
    ))
    [ "$_fda_reconciled" -eq "$_fda_walk_decl_fire_live_bytes" ] || {
        show_failure_logs "$_fda_stdout" "$_fda_stderr"
        fail "fired-declaration live attribution does not reconcile: live=$_fda_walk_decl_fire_live_bytes attributed=$_fda_reconciled"
    }
    _fda_residual_parts=$((
        _fda_walk_decl_fire_residual_committed_live_bytes +
        _fda_walk_decl_fire_residual_post_boundary_live_bytes +
        _fda_walk_decl_fire_residual_unattributed_live_bytes
    ))
    [ "$_fda_residual_parts" -eq "$_fda_walk_decl_fire_residual_live_bytes" ] || {
        show_failure_logs "$_fda_stdout" "$_fda_stderr"
        fail "fired-declaration residual attribution does not reconcile: residual=$_fda_walk_decl_fire_residual_live_bytes parts=$_fda_residual_parts"
    }
    _fda_unattributed=$_fda_walk_decl_fire_residual_unattributed_live_bytes
    if [ "$_fda_unattributed" -lt 0 ]; then
        _fda_unattributed=$((-_fda_unattributed))
    fi
    # The unattributed remainder tracks the size of the compiler's own source
    # (the selfhost compile is the probe).
    [ "$_fda_unattributed" -le 12582912 ] || {
        show_failure_logs "$_fda_stdout" "$_fda_stderr"
        fail "fired-declaration unattributed residual exceeds 12 MiB: $_fda_unattributed"
    }

    # A proportional ceiling on non-output retention. The generation counter
    # includes copy-out boundaries outside the declaration arena, hence a 2..3
    # cadence band instead of an equality against two.
    _fda_nonoutput_limit=$((_fda_walk_decl_fire_superseded_alloc_bytes / 4))
    [ "$_fda_walk_decl_fire_nonoutput_live_bytes" -le "$_fda_nonoutput_limit" ] || {
        show_failure_logs "$_fda_stdout" "$_fda_stderr"
        fail "fired-declaration non-output retention exceeds 25% of superseded allocation: live=$_fda_walk_decl_fire_nonoutput_live_bytes allocated=$_fda_walk_decl_fire_superseded_alloc_bytes"
    }
    _fda_walk_decl_generations=$(profile_counter_value_in "$1" "typecheck.macro.walk_decl_generations") || {
        show_failure_logs "$_fda_stdout" "$_fda_stderr"
        fail "missing fired-declaration generation count"
    }
    _fda_rotation_lower=$((_fda_walk_decl_generation_rotations * 2))
    _fda_rotation_upper=$((_fda_walk_decl_generation_rotations * 3))
    [ "$_fda_rotation_lower" -le "$_fda_walk_decl_generations" ] &&
        [ "$_fda_rotation_upper" -ge "$_fda_walk_decl_generations" ] || {
        show_failure_logs "$_fda_stdout" "$_fda_stderr"
        fail "declaration-generation rotation cadence left the batch-2 band: generations=$_fda_walk_decl_generations rotations=$_fda_walk_decl_generation_rotations"
    }

}

assert_lower_name_cache_storage_in() {
    _storage_file=$1
    _storage_stdout=$2
    _storage_stderr=$3
    profile_rows "$_storage_stdout" "$_storage_stderr" "$_storage_file" <<'ROWS'
l lower.name_cache.id_growth_views = 0
l lower.name_cache.logical_growth_views = 0
ROWS
    _storage_builds=$(profile_live_counter_value_in \
        "$_storage_file" lower.name_cache.builds) ||
        fail "missing name-cache build count"
    _storage_resets=$(profile_live_counter_value_in \
        "$_storage_file" lower.alias_overlay.resets) ||
        fail "missing alias-overlay reset count"
    _storage_capacity=$(profile_live_counter_value_in \
        "$_storage_file" lower.alias_overlay.capacity_slots) ||
        fail "missing alias-overlay capacity"
    _storage_growth=$(profile_live_counter_value_in \
        "$_storage_file" lower.alias_overlay.growth_slots) ||
        fail "missing alias-overlay allocation count"
    [ "$_storage_builds" -ge 2 ] && [ "$_storage_resets" -ge 2 ] &&
        [ "$_storage_capacity" -ge 16 ] &&
        [ "$_storage_growth" -le "$((2 * _storage_capacity))" ] || {
        show_failure_logs "$_storage_stdout" "$_storage_stderr"
        fail "name-cache tables grew or alias-overlay allocations scaled with views: builds=$_storage_builds resets=$_storage_resets capacity=$_storage_capacity growth_slots=$_storage_growth"
    }
}

assert_profile_total_peak_covers_live_in() {
    _file=$1
    _stdout=$2
    _stderr=$3
    if ! awk -F'|' '
        $1 == "compile-profile" && $2 == "total" {
            found = 1
            if (($6 + 0) < ($5 + 0)) bad = 1
        }
        END { exit found && !bad ? 0 : 1 }
    ' "$_file"; then
        show_failure_logs "$_stdout" "$_stderr"
        fail "compile-wide peak must cover the final live allocation delta"
    fi
}


case "${TYPELISP_COMPILE_PROFILE_EMBEDDED_TLCI_REUSE:-0}" in
    0)
        echo "[compile-profile] build embedded stdlib tlci input"
        scripts/build-embedded-stdlib-tlci.sh \
            "$COMPILER" target/embedded-stdlib-tlci/stdlib.tlci "$NL_HOST_OS"
        ;;
    1)
        echo "[compile-profile] reuse validated embedded stdlib tlci input"
        for reuse_file in \
            target/embedded-stdlib-tlci/stdlib.tlci \
            target/embedded-stdlib-tlci/stdlib.tlci.tlch \
            target/embedded-stdlib-tlci/modules.txt \
            "target/embedded-stdlib-tlci/prelude-surface-$NL_HOST_OS.rodata" \
            target/embedded-stdlib-tlci/source-hash.txt; do
            [ -s "$reuse_file" ] || \
                fail "validated embedded tlci handoff is missing: $reuse_file"
        done
        ;;
    *)
        fail "TYPELISP_COMPILE_PROFILE_EMBEDDED_TLCI_REUSE must be 0 or 1"
        ;;
esac
if PRODUCER_IDENTITY=$($COMPILER --producer-identity 2>/dev/null); then
    :
else
    # The published transition seed predates the dedicated command but reports
    # the same exact revision as the second field of its version line.
    PRODUCER_IDENTITY=$($COMPILER --version 2>/dev/null |
        awk 'NR == 1 && $1 == "typelisp" { print $2 }')
fi
if ! printf '%s\n' "$PRODUCER_IDENTITY" | grep -Eq '^[0-9a-f]{40}$'; then
    fail "compiler reported malformed producer identity: $PRODUCER_IDENTITY"
fi
mkdir -p target/build-stage0
COMPILER_COMMIT=$("$COMPILER" --version | awk 'NR == 1 && $1 == "typelisp" { print $2 }')
printf '%s\n' "$COMPILER_COMMIT" | grep -Eq '^[0-9a-f]{40}$' ||
    fail "compiler reported malformed commit: $COMPILER_COMMIT"
printf '%s' "$COMPILER_COMMIT" > target/build-stage0/git-hash.txt
printf '%s' "$PRODUCER_IDENTITY" > target/build-stage0/tree-hash.txt

ACTIVE_BG_PIDS=
WORKER_CHILD_PID=
cleanup_bg_pids() {
    for _bg_pid in $ACTIVE_BG_PIDS; do
        kill "$_bg_pid" 2>/dev/null || true
    done
    if [ -n "$WORKER_CHILD_PID" ]; then
        kill "$WORKER_CHILD_PID" 2>/dev/null || true
    fi
    for _bg_pid in $ACTIVE_BG_PIDS; do
        wait "$_bg_pid" 2>/dev/null || true
    done
    if [ -n "$WORKER_CHILD_PID" ]; then
        wait "$WORKER_CHILD_PID" 2>/dev/null || true
    fi
    ACTIVE_BG_PIDS=
    WORKER_CHILD_PID=
}
trap 'cleanup_bg_pids' EXIT
trap 'trap "" HUP INT TERM; cleanup_bg_pids; exit 1' HUP INT TERM

cleanup_worker_child() {
    if [ -n "$WORKER_CHILD_PID" ]; then
        kill "$WORKER_CHILD_PID" 2>/dev/null || true
        wait "$WORKER_CHILD_PID" 2>/dev/null || true
        WORKER_CHILD_PID=
    fi
}
init_worker_traps() {
    ACTIVE_BG_PIDS=
    WORKER_CHILD_PID=
    trap 'cleanup_worker_child' EXIT
    trap 'trap "" HUP INT TERM; cleanup_worker_child; exit 1' HUP INT TERM
}
run_tracked() {
    _rt_rc=0
    "$@" &
    WORKER_CHILD_PID=$!
    wait "$WORKER_CHILD_PID" || _rt_rc=$?
    WORKER_CHILD_PID=
    return "$_rt_rc"
}
run_tracked_in() {
    _rti_dir=$1
    shift
    _rt_rc=0
    (
        cd "$_rti_dir" &&
        exec "$@"
    ) &
    WORKER_CHILD_PID=$!
    wait "$WORKER_CHILD_PID" || _rt_rc=$?
    WORKER_CHILD_PID=
    return "$_rt_rc"
}

stage_readonly_tree() {
    _srt_src=$1
    _srt_dst=$2
    rm -rf "$_srt_dst"
    if [ "$NL_HOST_OS" != windows ]; then
        ln -s "$_srt_src" "$_srt_dst"
        return 0
    fi
    if ! cp -Rl "$_srt_src" "$_srt_dst" 2>/dev/null; then
        rm -rf "$_srt_dst"
        cp -R "$_srt_src" "$_srt_dst"
    fi
}

link_shared_readonly_tree() {
    _lsrt_src=$1
    _lsrt_dst=$2
    rm -rf "$_lsrt_dst"
    if [ "$NL_HOST_OS" != windows ]; then
        ln -s "$_lsrt_src" "$_lsrt_dst"
        return 0
    fi
    if command -v cygpath >/dev/null 2>&1 &&
        MSYS2_ARG_CONV_EXCL='*' cmd.exe /c mklink /J \
            "$(cygpath -w "$_lsrt_dst")" "$(cygpath -w "$_lsrt_src")" \
            >/dev/null 2>&1; then
        return 0
    fi
    stage_readonly_tree "$_lsrt_src" "$_lsrt_dst"
}

unlink_shared_readonly_tree() {
    _usrt_dst=$1
    if [ "$NL_HOST_OS" != windows ]; then
        rm -f "$_usrt_dst"
        return 0
    fi
    if command -v cygpath >/dev/null 2>&1; then
        MSYS2_ARG_CONV_EXCL='*' cmd.exe /c rmdir "$(cygpath -w "$_usrt_dst")" \
            >/dev/null 2>&1 && return 0
    fi
    rm -rf "$_usrt_dst"
}

SURFACE_SHARED_TREE="$WORKDIR/surface-shared-tree"

prepare_surface_shared_tree() {
    rm -rf "$SURFACE_SHARED_TREE"
    mkdir -p "$SURFACE_SHARED_TREE"
    stage_readonly_tree "$ROOT/src" "$SURFACE_SHARED_TREE/src"
    stage_readonly_tree "$ROOT/stdlib" "$SURFACE_SHARED_TREE/stdlib"
}

# Build a harness CLI with its original cfgs and roots. The Windows batch
# plan can hand the same linker a COFF object without writing/reading assembly.
build_profile_cli() {
    _pc_label=$1
    _pc_source=$2
    _pc_asm=$3
    _pc_obj=$4
    _pc_bin=$5
    _pc_out=$6
    _pc_err=$7
    shift 7
    echo "[compile-profile] compile $_pc_label"
    if [ "$NL_HOST_OS" = windows ]; then
        _pc_batch="$_pc_asm.batch"
        _pc_plan="$_pc_asm.plan"
        printf '%s|%s|%s\n' "$(batch_path "$_pc_source")" \
            "$(batch_path "$_pc_obj")" "$(batch_path "$_pc_asm")" > "$_pc_batch"
        run_logged "$_pc_out" "$_pc_err" "$_pc_label compile failed" \
            "$COMPILER" compile --batch "$_pc_batch" --windows-coff-plan "$_pc_plan" \
            --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) "$@"
        awk -f scripts/validate-windows-coff-plan.awk "$_pc_batch" "$_pc_plan" \
            > "$_pc_plan.validated" || fail "$_pc_label returned an invalid COFF plan"
        IFS='|' read -r _pc_input _pc_kind _pc_selected _pc_reason _pc_object \
            _pc_assembly _pc_forced _pc_needs_archive < "$_pc_plan.validated"
        case "$_pc_kind" in
            coff-object)
                [ -s "$_pc_obj" ] && [ ! -e "$_pc_asm" ] ||
                    fail "$_pc_label did not produce only its planned COFF object"
                ;;
            assembly)
                [ -s "$_pc_asm" ] && [ ! -e "$_pc_obj" ] ||
                    fail "$_pc_label did not produce only its planned assembly"
                if ! assemble_compiler_output "$COMPILER" "$_pc_label" "$_pc_asm" "$_pc_obj" \
                    >> "$_pc_out" 2>> "$_pc_err"; then
                    show_failure_logs "$_pc_out" "$_pc_err"
                    fail "$_pc_label assembly failed"
                fi
                ;;
        esac
        _pc_archive=
        if [ "$_pc_needs_archive" = stdlib-archive ]; then
            _pc_archive=${TYPELISP_NATIVE_LINK_STDLIB_ARCHIVE:-}
            [ -f "$_pc_archive" ] || _pc_archive=$(native_link_resolve_stdlib_archive)
            [ -s "$_pc_archive" ] || fail "$_pc_label is missing its planned stdlib archive"
        fi
        if link_native_object "$_pc_label" "$_pc_obj" "$_pc_bin" _tl_start "$_pc_archive" \
            >> "$_pc_out" 2>> "$_pc_err"; then
            return
        fi
    else
        run_logged "$_pc_out" "$_pc_err" "$_pc_label compile failed" \
            "$COMPILER" compile "$_pc_source" -o "$_pc_asm" --target "$NL_BOOTSTRAP_TARGET" \
            $(native_target_cfg_args) "$@"
        if assemble_and_link "$COMPILER" "$_pc_label" "$_pc_asm" "$_pc_obj" "$_pc_bin" \
            >> "$_pc_out" 2>> "$_pc_err"; then
            return
        fi
    fi
    show_failure_logs "$_pc_out" "$_pc_err"
    fail "$_pc_label link failed"
}

# surface_fallback LABEL REL_FILE VALUE: stage an isolated copy of src/stdlib
# and target/{build-stage0,embedded-stdlib-tlci} where REL_FILE holds VALUE,
# build the profile CLI from that isolated tree without mutating $ROOT/target,
# and verify its compile of the arithmetic fixture falls back to the source
# prelude. Assembly parity against SURFACE_SOURCE_ASM is checked after join.
surface_fallback() {
    _sf=$WORKDIR/surface-$1
    _sf_root="$WORKDIR/surface-$1-root"
    rm -rf "$_sf_root"
    mkdir -p "$_sf_root/target/build-stage0" "$_sf_root/target/embedded-stdlib-tlci"
    link_shared_readonly_tree "$SURFACE_SHARED_TREE/src" "$_sf_root/src"
    link_shared_readonly_tree "$SURFACE_SHARED_TREE/stdlib" "$_sf_root/stdlib"
    cp "$ROOT/target/build-stage0/git-hash.txt" "$_sf_root/target/build-stage0/git-hash.txt"
    cp "$ROOT/target/build-stage0/tree-hash.txt" "$_sf_root/target/build-stage0/tree-hash.txt"
    cp "$ROOT/target/embedded-stdlib-tlci/stdlib.tlci.tlch" "$_sf_root/target/embedded-stdlib-tlci/stdlib.tlci.tlch"
    cp "$ROOT/target/embedded-stdlib-tlci/source-hash.txt" "$_sf_root/target/embedded-stdlib-tlci/source-hash.txt"
    printf '%s' "$3" > "$_sf_root/$2"
    build_profile_cli "surface-$1-profile-cli" "$_sf_root/src/main.tl" \
        "$_sf-profile.s" "$_sf-profile.$NL_OBJ_EXT" "$_sf-profile$NL_BIN_EXT" \
        "$_sf-build.stdout" "$_sf-build.stderr" \
        --stdlib-root "$_sf_root/stdlib" --stdlib-root "$_sf_root/src" \
        --cfg compiler-build-identity --cfg compile-profile --cfg embedded-stdlib-tlci
    unlink_shared_readonly_tree "$_sf_root/src"
    unlink_shared_readonly_tree "$_sf_root/stdlib"
    rm -rf "$_sf_root"
    run_logged "$_sf.stdout" "$_sf.stderr" "$1 surface fallback fixture failed" \
        "$_sf-profile$NL_BIN_EXT" compile tests/integration/arithmetic.tl -o "$_sf.s" \
        --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args)
    profile_rows "$_sf.stdout" "$_sf.stderr" <<'ROWS'
has compile-profile-detail|prelude.source_pipeline_entries|1
has compile-profile-detail|prelude.hydrations|0
ROWS
}

MISMATCH_PRODUCER_IDENTITY=0000000000000000000000000000000000000000
if [ "$MISMATCH_PRODUCER_IDENTITY" = "$PRODUCER_IDENTITY" ]; then
    MISMATCH_PRODUCER_IDENTITY=1111111111111111111111111111111111111111
fi

run_profile_build() {
    build_profile_cli profile-enabled-cli src/main.tl "$PROFILE_ASM" "$PROFILE_OBJ" "$PROFILE_BIN" \
        "$BUILD_STDOUT" "$BUILD_STDERR" --stdlib-root stdlib --stdlib-root src \
        --cfg compiler-build-identity --cfg compile-profile --cfg embedded-stdlib-tlci \
        --cfg tlci-native-route-stress --cfg dependency-tlci-verification
}

run_summary_and_compiler_lane() {
    PROFILE_ROWS_FILE="$WORKDIR/profile-rows-summary.txt"
    build_profile_cli compact-summary-cli src/main.tl "$SUMMARY_ASM" "$SUMMARY_OBJ" "$SUMMARY_BIN" \
        "$SUMMARY_BUILD_STDOUT" "$SUMMARY_BUILD_STDERR" --stdlib-root stdlib --stdlib-root src \
        --cfg compile-profile --cfg compile-profile-summary

    echo "[compile-profile] verify compact summary schema and bound"
    run_logged "$SUMMARY_CHECK_STDOUT" "$SUMMARY_CHECK_STDERR" "compact-summary fixture compile failed" \
        "$SUMMARY_BIN" compile tests/integration/arithmetic.tl -o "$SUMMARY_OUTPUT_ASM" \
        --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) --stdlib-root stdlib
    profile_rows "$SUMMARY_CHECK_STDOUT" "$SUMMARY_CHECK_STDERR" <<'ROWS'
has compile-profile-summary|scope|kind|rank|name|elapsed_ms|calls
has compile-profile-summary|optimizer|pass|
has compile-profile-summary|optimizer|pass|0|<remainder>|
has compile-profile-summary|optimizer|function|
has compile-profile-summary|optimizer|function|0|<remainder>|
has compile-profile-summary|optimizer|module|
has compile-profile-summary|optimizer|module|0|<remainder>|
has compile-profile-summary|backend|function|
has compile-profile-summary|backend|function|0|<remainder>|
has compile-profile-summary|backend|module|
has compile-profile-summary|backend|module|0|<remainder>|
has compile-profile|total|
lacks compile-profile-detail|
ROWS
    summary_lines=$(grep -c '^compile-profile-summary|' "$SUMMARY_CHECK_STDERR")
    if [ "$summary_lines" -gt 46 ]; then
        show_failure_logs "$SUMMARY_CHECK_STDOUT" "$SUMMARY_CHECK_STDERR"
        fail "compact summary exceeded 46 rows: $summary_lines"
    fi
    if ! awk -F'|' '
        $1 == "compile-profile-summary" && $2 != "scope" {
            key = $2 "|" $3
            if ($4 != 0 && $4 != previous[key] + 1) bad = 1
            if ($4 != 0) previous[key] = $4
        }
        END { exit bad ? 1 : 0 }
    ' "$SUMMARY_CHECK_STDERR"; then
        fail "compact summary ranks are not stable ascending rows"
    fi

    echo "[compile-profile] verify normal compiler has no profile output"
    run_logged "$NORMAL_CHECK_STDOUT" "$NORMAL_CHECK_STDERR" "normal fixture compile failed" \
        "$COMPILER" compile tests/integration/arithmetic.tl -o "$NORMAL_OUTPUT_ASM" \
        --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) --stdlib-root stdlib
    profile_rows "$NORMAL_CHECK_STDOUT" "$NORMAL_CHECK_STDERR" <<'ROWS'
lacks compile-profile
ROWS

    printf '%s|%s\n%s|%s\n' \
        "$(batch_path "$ROOT/tests/integration/arithmetic.tl")" "$(batch_path "$NORMAL_BATCH_ARITH")" \
        "$(batch_path "$ROOT/tests/integration/functions.tl")" "$(batch_path "$NORMAL_BATCH_FUNCTIONS")" > "$NORMAL_BATCH_LIST"
    # $PROFILE_BIN lives in $WORKDIR without a sibling sysroot while $COMPILER may
    # carry one; disable prebuilt stdlib here so the assembly parity check below
    # compares identical compilation paths.
    run_logged "$NORMAL_BATCH_STDOUT" "$NORMAL_BATCH_STDERR" "normal batch fixture failed" \
        "$COMPILER" compile --batch "$NORMAL_BATCH_LIST" --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) --stdlib-root stdlib --no-prebuilt-stdlib
    profile_rows "$NORMAL_BATCH_STDOUT" "$NORMAL_BATCH_STDERR" <<'ROWS'
lacks compile-batch-profile
ROWS

    echo "[compile-profile] scan scratch allocation regression"
    mkdir -p "$WORKDIR/scan-growth"
    run_tracked_in "$WORKDIR/scan-growth" \
        "$COMPILER" test "$ROOT/src/tests/scan_storage_growth.tl" \
        --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
        --cfg compile-profile --opt-level 2 --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src"

    echo "[compile-profile] verify producer-compiler-mismatched surface fallback"
    surface_fallback producer-mismatch target/build-stage0/tree-hash.txt "$MISMATCH_PRODUCER_IDENTITY"
}

run_comptime_host_smoke() {
    echo "[compile-profile] verify native comptime host metadata parity"
    run_logged "$COMPTIME_HOST_SMOKE_STDOUT" "$COMPTIME_HOST_SMOKE_STDERR" "native comptime host metadata smoke compile failed" \
        "$PROFILE_BIN" compile src/tests/comptime_host_smoke.tl \
        -o "$COMPTIME_HOST_SMOKE_ASM" --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) --stdlib-root stdlib --stdlib-root src
    if ! assemble_and_link "$PROFILE_BIN" \
        comptime-host-smoke \
        "$COMPTIME_HOST_SMOKE_ASM" \
        "$COMPTIME_HOST_SMOKE_OBJ" \
        "$COMPTIME_HOST_SMOKE_BIN" \
        >> "$COMPTIME_HOST_SMOKE_STDOUT" 2>> "$COMPTIME_HOST_SMOKE_STDERR"; then
        show_failure_logs "$COMPTIME_HOST_SMOKE_STDOUT" "$COMPTIME_HOST_SMOKE_STDERR"
        fail "native comptime host metadata smoke link failed"
    fi
    COMPTIME_HOST_SMOKE_STATUS=0
    run_tracked "$COMPTIME_HOST_SMOKE_BIN" \
        >> "$COMPTIME_HOST_SMOKE_STDOUT" 2>> "$COMPTIME_HOST_SMOKE_STDERR" || COMPTIME_HOST_SMOKE_STATUS=$?
    if [ "$COMPTIME_HOST_SMOKE_STATUS" -ne 42 ]; then
        show_failure_logs "$COMPTIME_HOST_SMOKE_STDOUT" "$COMPTIME_HOST_SMOKE_STDERR"
        fail "native comptime host metadata smoke expected exit 42, got $COMPTIME_HOST_SMOKE_STATUS"
    fi
}

run_profile_fixtures_a() {
    PROFILE_ROWS_FILE="$WORKDIR/profile-rows-a.txt"
    # This also compiles the extracted poison-name helpers of the dotted-constructor
    # cache.
    echo "[compile-profile] verify dense macro profile storage and helper layout"
    run_logged "$WORKDIR/typecheck-smoke.stdout" "$WORKDIR/typecheck-smoke.stderr" "dense macro profile storage smoke failed" \
        "$PROFILE_BIN" run src/tests/compiler_typecheck_smoke.tl \
        --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) --stdlib-root stdlib \
        --stdlib-root src --cfg compile-profile --cfg test

    echo "[compile-profile] verify package-test native structural equality"
    run_logged "$BUILD_CLI_TEST_STDOUT" "$BUILD_CLI_TEST_STDERR" "profile package-test native structural equality failed" \
        "$PROFILE_BIN" test --check src/build_cli_core_tests.tl --target "$NL_BOOTSTRAP_TARGET" \
        --stdlib-root stdlib

    echo "[compile-profile] verify hydrated prelude bypass and source parity"
    run_logged "$SURFACE_HYDRATED_STDOUT" "$SURFACE_HYDRATED_STDERR" "hydrated prelude profile fixture failed" \
        "$PROFILE_BIN" compile tests/integration/arithmetic.tl -o "$SURFACE_HYDRATED_ASM" \
        --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args)
    profile_rows "$SURFACE_HYDRATED_STDOUT" "$SURFACE_HYDRATED_STDERR" <<'ROWS'
has compile-profile-detail|prelude.source_pipeline_entries|0
has compile-profile-detail|prelude.hydrations|1
has compile-profile-detail|prelude.macro_walk_decl_visits|0
has compile-profile-detail|prelude.typecheck_decl_checks|0
ROWS
    run_logged "$SURFACE_SOURCE_STDOUT" "$SURFACE_SOURCE_STDERR" "source prelude parity fixture failed" \
        "$PROFILE_BIN" compile tests/integration/arithmetic.tl -o "$SURFACE_SOURCE_ASM" \
        --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) --stdlib-root stdlib
    profile_rows "$SURFACE_SOURCE_STDOUT" "$SURFACE_SOURCE_STDERR" <<'ROWS'
has compile-profile-detail|prelude.source_pipeline_entries|1
has compile-profile-detail|prelude.hydrations|0
ROWS
    assert_intern_storage_schema_in \
        "$SURFACE_SOURCE_STDERR" \
        "$SURFACE_SOURCE_STDOUT" \
        "$SURFACE_SOURCE_STDERR"
    cmp "$SURFACE_HYDRATED_ASM" "$SURFACE_SOURCE_ASM" >/dev/null ||
        fail "hydrated prelude assembly differs from source prelude output"

echo "[compile-profile] verify macro detach structural-change decision"
run_logged "$DETACH_NOCHANGE_STDOUT" "$DETACH_NOCHANGE_STDERR" "macro detach no-change fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/compile_profile_macro_detach_unchanged.tl \
    -o "$DETACH_NOCHANGE_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root stdlib
profile_rows "$DETACH_NOCHANGE_STDOUT" "$DETACH_NOCHANGE_STDERR" <<'ROWS'
l lower.macro_detach.fast_path_hits = 1
l lower.macro_detach.fast_path_misses = 0
l lower.macro_detach.change_reasons = 0
ROWS

run_logged "$DETACH_CHANGED_STDOUT" "$DETACH_CHANGED_STDERR" "macro detach changed fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/compile_profile_macro_detail.tl \
    -o "$DETACH_CHANGED_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root stdlib
profile_rows "$DETACH_CHANGED_STDOUT" "$DETACH_CHANGED_STDERR" <<'ROWS'
l lower.macro_detach.fast_path_hits = 0
l lower.macro_detach.fast_path_misses = 1
has compile-profile|lower.macro_handoff|
has compile-profile|lower.macro_expand|
has compile-profile|lower.macro_finalize|
l lower.macro_detach.change_reasons >= 1
has compile-profile|typecheck.macro.retention_retired_symbol_rotations|
has compile-profile|typecheck.macro.retention_expansion_scratch_creations|
has compile-profile|typecheck.macro.retention_active_generation_rotations|
has compile-profile|typecheck.macro.retention_retired_generation_rotations|
has compile-profile|typecheck.macro.retention_live_symbols_max_bytes|
has compile-profile|typecheck.macro.retention_retired_symbols_max_bytes|
has compile-profile|typecheck.macro.retention_expansion_scratch_max_bytes|
has compile-profile|typecheck.macro.retention_active_generations_max_bytes|
has compile-profile|typecheck.macro.retention_retired_generations_max_bytes|
# Every declaration-generation rotation rewinds the walk's one generation arena
# instead of mapping a fresh one (#7934).
c typecheck.macro.walk_decl_generation_rotations >= 2
c typecheck.macro.retention_generation_arenas_mapped <= 1
ROWS
assert_lifetime_ledger_in \
    "$DETACH_CHANGED_STDERR" \
    "$DETACH_CHANGED_STDOUT" \
    "$DETACH_CHANGED_STDERR"
assert_lifetime_ledger_controls "$DETACH_CHANGED_STDERR"

# Each pool context allocates two cells in the long-lived load+macro arena, so
# the macro walk may build only a bounded number per fired declaration.
# Preparing a transformer compares pool lengths and builds none (#7937); a path
# that builds one per transformer run exceeds the bound on this fixture, whose
# fired declarations each run several expression macros.
echo "[compile-profile] verify macro transformer preparation builds no pool context"
run_logged "$POOL_PREPARE_STDOUT" "$POOL_PREPARE_STDERR" "profiled macro pool preparation fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_macro_pool_prepare.tl \
    --stdlib-root . --stdlib-root stdlib
POOL_PREPARE_FIRES=$(profile_counter_value_in "$POOL_PREPARE_STDERR" "typecheck.macro.walk_decl_fire_count") &&
    POOL_PREPARE_CONTEXTS=$(profile_counter_value_in "$POOL_PREPARE_STDERR" "typecheck.macro.walk_decl_fire_pool_contexts") || {
    show_failure_logs "$POOL_PREPARE_STDOUT" "$POOL_PREPARE_STDERR"
    fail "missing macro pool-context counters"
}
[ "$POOL_PREPARE_FIRES" -ge 30 ] || {
    show_failure_logs "$POOL_PREPARE_STDOUT" "$POOL_PREPARE_STDERR"
    fail "macro pool preparation fixture fired $POOL_PREPARE_FIRES declarations, expected at least 30"
}
[ "$POOL_PREPARE_CONTEXTS" -le $((7 * POOL_PREPARE_FIRES)) ] || {
    show_failure_logs "$POOL_PREPARE_STDOUT" "$POOL_PREPARE_STDERR"
    fail "macro walk built $POOL_PREPARE_CONTEXTS pool contexts for $POOL_PREPARE_FIRES fired declarations, more than 7 per fire"
}

# Lowering releases each module's local view after the module's last
# declaration segment (#8372): every view built is released, including on a
# fixture whose modules are left and revisited.
echo "[compile-profile] verify module-local views are released after their last segment"
run_logged "$MODULE_VIEW_STDOUT" "$MODULE_VIEW_STDERR" "profiled module view release fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/compile_profile_module_view_release.tl \
    -o "$MODULE_VIEW_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root . --stdlib-root stdlib --stdlib-root tests/integration
MODULE_VIEW_BUILT=$(profile_live_counter_value_in "$MODULE_VIEW_STDERR" "lower.module_local_view.entries") &&
    MODULE_VIEW_RELEASED=$(profile_live_counter_value_in "$MODULE_VIEW_STDERR" "lower.module_local_view.released") &&
    MODULE_VIEW_REVISITS=$(profile_live_counter_value_in "$MODULE_VIEW_STDERR" "lower.module_local_view.hits") || {
    show_failure_logs "$MODULE_VIEW_STDOUT" "$MODULE_VIEW_STDERR"
    fail "missing module-local view counters"
}
[ "$MODULE_VIEW_BUILT" -ge 3 ] && [ "$MODULE_VIEW_REVISITS" -ge 1 ] || {
    show_failure_logs "$MODULE_VIEW_STDOUT" "$MODULE_VIEW_STDERR"
    fail "module view fixture built $MODULE_VIEW_BUILT views with $MODULE_VIEW_REVISITS revisits, expected at least 3 and 1"
}
[ "$MODULE_VIEW_RELEASED" -eq "$MODULE_VIEW_BUILT" ] || {
    show_failure_logs "$MODULE_VIEW_STDOUT" "$MODULE_VIEW_STDERR"
    fail "lowering released $MODULE_VIEW_RELEASED of $MODULE_VIEW_BUILT module-local views"
}

echo "[compile-profile] verify compile-wide peak survives nested reset"
run_logged "$PEAK_RESET_STDOUT" "$PEAK_RESET_STDERR" "compile-wide nested peak reset fixture failed" \
    "$PROFILE_BIN" run tests/integration/compile_profile_nested_peak_reset.tl \
    --cfg compile-profile --stdlib-root . --stdlib-root stdlib --stdlib-root src

echo "[compile-profile] verify nested child job peak and one run total"
# The enclosing job notes its peak before the child starts; the child's own
# cells absorb its phase resets, so the parent's peak covers the child's.
run_logged "$NESTED_CHILD_STDOUT" "$NESTED_CHILD_STDERR" "nested child job peak fixture failed" \
    "$PROFILE_BIN" run tests/integration/compile_profile_nested_child_peak.tl \
    --cfg compile-profile --stdlib-root . --stdlib-root stdlib --stdlib-root src
# `run` compiles its source as one source-tool job with one total row (#11220).
profile_rows "$NESTED_CHILD_STDOUT" "$NESTED_CHILD_STDERR" <<'ROWS'
lines 1 compile-profile|total|
ROWS
assert_profile_total_peak_covers_live_in \
    "$NESTED_CHILD_STDERR" \
    "$NESTED_CHILD_STDOUT" \
    "$NESTED_CHILD_STDERR"

echo "[compile-profile] verify one total row per REPL source-tool compile"
# Two evaluated lines compile two source-tool jobs; the declaration only
# typechecks.
printf '%s\n' '(+ 1 2)' '(define answer : i64 42)' '(* answer 2)' .exit \
    > "$REPL_TOTAL_INPUT"
run_logged "$REPL_TOTAL_STDOUT" "$REPL_TOTAL_STDERR" "profiled REPL session failed" \
    sh -c 'exec "$0" repl < "$1"' "$PROFILE_BIN" "$REPL_TOTAL_INPUT"
grep -qx 'tl> 3' "$REPL_TOTAL_STDOUT" && grep -q '^tl> tl> 84$' "$REPL_TOTAL_STDOUT" || {
    show_failure_logs "$REPL_TOTAL_STDOUT" "$REPL_TOTAL_STDERR"
    fail "profiled REPL session printed unexpected results"
}
profile_rows "$REPL_TOTAL_STDOUT" "$REPL_TOTAL_STDERR" <<'ROWS'
lines 2 compile-profile|total|
ROWS
assert_profile_total_peak_covers_live_in \
    "$REPL_TOTAL_STDERR" \
    "$REPL_TOTAL_STDOUT" \
    "$REPL_TOTAL_STDERR"

echo "[compile-profile] verify zeroed array allocation counts"
run_logged "$WORKDIR/make-array.stdout" "$WORKDIR/make-array.stderr" "zeroed array allocation count fixture failed" \
    "$PROFILE_BIN" run tests/integration/make_array_allocation_profile.tl \
    --cfg compile-profile --stdlib-root . --stdlib-root stdlib

echo "[compile-profile] verify per-entry batch memory boundaries"
printf '%s|%s\n%s|%s\n' \
    "$(batch_path "$ROOT/tests/integration/arithmetic.tl")" "$(batch_path "$BATCH_ARITH")" \
    "$(batch_path "$ROOT/tests/integration/functions.tl")" "$(batch_path "$BATCH_FUNCTIONS")" > "$BATCH_LIST"
if [ "$NL_HOST_OS" = windows ]; then
    command -v pwsh >/dev/null 2>&1 || fail "pwsh is required for Windows batch memory telemetry"
    # The target selects the same Windows aliases as native_target_cfg_args.
    # The sampler resolves the same explicit stdlib root to an absolute path.
    run_logged "$WORKDIR/windows-memory.stdout" "$WORKDIR/windows-memory.stderr" \
        "Windows batch memory sampler failed" \
        pwsh -NoProfile -File scripts/measure-compile-batch-memory.ps1 \
        -Compiler "$PROFILE_BIN" -Batch "$BATCH_LIST" -OutputDir "$WINDOWS_MEMORY_DIR" \
        -Target "$NL_BOOTSTRAP_TARGET" -StdlibRoot stdlib
    windows_memory_rows=$(awk 'NR > 1 { rows++ } END { print rows + 0 }' \
        "$WINDOWS_MEMORY_DIR/memory.tsv")
    [ "$windows_memory_rows" -eq 12 ] ||
        fail "Windows batch memory sampler expected 12 rows, got $windows_memory_rows"
    cp "$WINDOWS_MEMORY_DIR/stdout.log" "$BATCH_STDOUT"
    # StreamWriter uses Windows CRLF, while the schema asserts exact fields.
    awk '{ sub(/\r$/, ""); print }' "$WINDOWS_MEMORY_DIR/stderr.log" > "$BATCH_STDERR"
else
    run_logged "$BATCH_STDOUT" "$BATCH_STDERR" "profile batch fixture failed" \
        "$PROFILE_BIN" compile --batch "$BATCH_LIST" --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) --stdlib-root stdlib
fi
assert_batch_memory_boundaries() {
profile_rows "$1" "$2" <<'ROWS'
lines 1 compile-batch-profile|entry_ordinal|marker|
lines 1 compile-batch-profile|0|entry-start|
lines 1 compile-batch-profile|0|emit-complete|
lines 1 compile-batch-profile|0|owned-pool-release|
lines 1 compile-batch-profile|0|intern-session-cleanup|
lines 1 compile-batch-profile|0|lower-cleanup|
lines 1 compile-batch-profile|0|scratch-destroy-steady|
lines 1 compile-batch-profile|1|entry-start|
lines 1 compile-batch-profile|1|emit-complete|
lines 1 compile-batch-profile|1|owned-pool-release|
lines 1 compile-batch-profile|1|intern-session-cleanup|
lines 1 compile-batch-profile|1|lower-cleanup|
lines 1 compile-batch-profile|1|scratch-destroy-steady|
lines 2 compile-profile|intern.records.source_live|
lines 2 compile-profile|intern.records.source_capacity|
lines 2 compile-profile|intern.records.generated_live|
lines 2 compile-profile|intern.records.generated_capacity|
lines 2 compile-profile|intern.records.source_resizes|
lines 2 compile-profile|intern.records.generated_resizes|
lines 2 compile-profile|intern.records.reserved_bytes|
lines 2 compile-profile|intern.source_map.live|
lines 2 compile-profile|intern.source_map.capacity|
lines 2 compile-profile|intern.source_map.probes_total|
lines 2 compile-profile|intern.source_map.probe_max|
lines 2 compile-profile|intern.source_map.resizes|
lines 2 compile-profile|intern.source_map.reserved_bytes|
lines 2 compile-profile|intern.canonical_map.live|
lines 2 compile-profile|intern.canonical_map.capacity|
lines 2 compile-profile|intern.canonical_map.probes_total|
lines 2 compile-profile|intern.canonical_map.probe_max|
lines 2 compile-profile|intern.canonical_map.resizes|
lines 2 compile-profile|intern.canonical_map.reserved_bytes|
ROWS
if ! awk -F'|' '
    $1 == "compile-batch-profile" && $2 != "entry_ordinal" {
        if (NF != 9 || $2 !~ /^[0-9]+$/ || $4 !~ /^-?[0-9]+$/ ||
            $5 !~ /^-?[0-9]+$/ || $6 !~ /^-?[0-9]+$/ ||
            $7 !~ /^-?[0-9]+$/ || $8 !~ /^-?[0-9]+$/ ||
            $9 !~ /^-?[0-9]+$/) bad = 1
        rows++
    }
    END { exit rows == 12 && !bad ? 0 : 1 }
' "$2"; then
    show_failure_logs "$1" "$2"
    fail "batch profile rows do not match the stable nine-field schema"
fi
if ! awk -F'|' '
    $1 == "compile-batch-profile" && $3 == "owned-pool-release" {
        rows++
        if (($7 + 0) > 1048576) bad = 1
    }
    END { exit rows == 2 && !bad ? 0 : 1 }
' "$2"; then
    show_failure_logs "$1" "$2"
    fail "post-emission pool release rematerialized more than 1 MiB"
fi
if ! awk -F'|' '
    $1 == "compile-batch-profile" && $2 == 0 && $3 == "entry-start" {
        starts++
        if (($8 + 0) <= 0 || ($9 + 0) != 0) bad = 1
    }
    $1 == "compile-batch-profile" && $3 == "scratch-destroy-steady" {
        steady++
        drift = $9 + 0
        if (drift < 0) drift = -drift
        if (drift > 4194304) bad = 1
    }
    END { exit starts == 1 && steady == 2 && !bad ? 0 : 1 }
' "$2"; then
    show_failure_logs "$1" "$2"
    fail "batch absolute live baseline drift exceeded 4 MiB"
fi
}
assert_batch_memory_boundaries "$BATCH_STDOUT" "$BATCH_STDERR"

echo "[compile-profile] verify COFF batch plan memory boundaries"
COFF_BATCH_LIST="$WORKDIR/profile-coff-batch.txt"
COFF_BATCH_PLAN="$WORKDIR/profile-coff-batch.plan"
COFF_BATCH_STDOUT="$WORKDIR/profile-coff-batch.stdout"
COFF_BATCH_STDERR="$WORKDIR/profile-coff-batch.stderr"
: > "$COFF_BATCH_LIST"
: > "$COFF_BATCH_PLAN.expected"
for coff_fixture in tests/integration/arithmetic.tl tests/integration/functions.tl; do
    coff_name=$(basename "$coff_fixture" .tl)
    coff_source=$(batch_path "$ROOT/$coff_fixture")
    coff_object=$(batch_path "$WORKDIR/profile-coff-$coff_name.obj")
    coff_assembly=$(batch_path "$WORKDIR/profile-coff-$coff_name.s")
    printf '%s|%s|%s\n' "$coff_source" "$coff_object" "$coff_assembly" >> "$COFF_BATCH_LIST"
    printf '%s|coff-object|%s|none|none\n' "$coff_source" "$coff_object" >> "$COFF_BATCH_PLAN.expected"
done
run_logged "$COFF_BATCH_STDOUT" "$COFF_BATCH_STDERR" "profile COFF batch fixture failed" \
    "$PROFILE_BIN" compile --batch "$COFF_BATCH_LIST" --windows-coff-plan "$COFF_BATCH_PLAN" \
    --target windows-x86_64 --cfg windows --cfg target-windows --cfg os-windows \
    --no-prebuilt-stdlib --stdlib-root stdlib
assert_batch_memory_boundaries "$COFF_BATCH_STDOUT" "$COFF_BATCH_STDERR"
profile_rows "$COFF_BATCH_STDOUT" "$COFF_BATCH_STDERR" <<'ROWS'
lines 2 compile-profile|assemble.coff-object|
ROWS
cmp "$COFF_BATCH_PLAN.expected" "$COFF_BATCH_PLAN" ||
    fail "profile COFF batch did not exercise two object rows"
if ! run_tracked "$PROFILE_BIN" compile tests/integration/arithmetic.tl \
    -o "$BATCH_SINGLE_ARITH" --target "$NL_BOOTSTRAP_TARGET" \
    $(native_target_cfg_args) --stdlib-root stdlib \
    > "$BATCH_SINGLE_STDOUT" 2> "$BATCH_SINGLE_STDERR" ||
   ! run_tracked "$PROFILE_BIN" compile tests/integration/functions.tl \
    -o "$BATCH_SINGLE_FUNCTIONS" --target "$NL_BOOTSTRAP_TARGET" \
    $(native_target_cfg_args) --stdlib-root stdlib \
    >> "$BATCH_SINGLE_STDOUT" 2>> "$BATCH_SINGLE_STDERR"; then
    show_failure_logs "$BATCH_SINGLE_STDOUT" "$BATCH_SINGLE_STDERR"
    fail "profile single-entry parity fixture failed"
fi
cmp "$BATCH_ARITH" "$BATCH_SINGLE_ARITH" >/dev/null ||
    fail "profile batch arithmetic assembly differs from one-entry output"
cmp "$BATCH_FUNCTIONS" "$BATCH_SINGLE_FUNCTIONS" >/dev/null ||
    fail "profile batch functions assembly differs from one-entry output"

echo "[compile-profile] verify failed-entry marker and diagnostic attribution"
printf '%s|%s\n%s|%s\n' \
    "$(batch_path "$ROOT/tests/integration/arithmetic.tl")" "$(batch_path "$FAILED_BATCH_FIRST")" \
    "$(batch_path "$ROOT/tests/integration/functions.tl")" "$(batch_path "$FAILED_BATCH_SECOND")" > "$FAILED_BATCH_LIST"
if run_tracked "$PROFILE_BIN" compile --batch "$FAILED_BATCH_LIST" \
    --target "$NL_BOOTSTRAP_TARGET" \
    $(native_target_cfg_args) \
    --stdlib-root stdlib \
    > "$FAILED_BATCH_STDOUT" 2> "$FAILED_BATCH_STDERR"; then
    show_failure_logs "$FAILED_BATCH_STDOUT" "$FAILED_BATCH_STDERR"
    fail "profile batch with invalid second entry unexpectedly passed"
fi
profile_rows "$FAILED_BATCH_STDOUT" "$FAILED_BATCH_STDERR" <<'ROWS'
has compile: batch source failed:
has functions.tl
lines 1 compile-batch-profile|1|emit-complete|
ROWS
if ! grep '^compile-batch-profile|1|emit-complete|' "$FAILED_BATCH_STDERR" >/dev/null; then
    show_failure_logs "$FAILED_BATCH_STDOUT" "$FAILED_BATCH_STDERR"
    fail "failed-entry emit marker was not independently parseable"
fi
cmp "$FAILED_BATCH_FIRST" "$BATCH_ARITH" >/dev/null ||
    fail "successful output before failed batch entry changed"

    expected_heavy_sources='compiler_typecheck_smoke|src/tests/compiler_typecheck_smoke.tl
compiler_lower_smoke|src/tests/compiler_lower_smoke.tl
compiler_backend_smoke|src/tests/compiler_backend_smoke.tl
doc_test_smoke|src/tests/doc_test_smoke.tl
compiler_driver_pic_smoke|src/tests/compiler_driver_pic_smoke.tl'
    actual_heavy_sources=$(scripts/measure-heavy-closure-profile.sh --list)
    if [ "$actual_heavy_sources" != "$expected_heavy_sources" ]; then
        fail "heavy-closure harness source list changed"
    fi
}

run_selfhost_probe() {
    # A source selfhost compile exercises the compiler's embedded canonical stdlib
    # payloads and the retention/attribution invariants on the largest input. The
    # probe is Windows-only.
if [ "$NL_HOST_OS" = windows ]; then
    echo "[compile-profile] selfhost embedded-stdlib allocation probe"
    run_logged "$SELFHOST_STDOUT" "$SELFHOST_STDERR" "profile-enabled selfhost compile failed" \
        "$PROFILE_BIN" compile src/main.tl -o "$SELFHOST_ASM" \
        --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) --stdlib-root stdlib \
        --stdlib-root src --cfg compile-profile
    assert_profile_total_peak_covers_live_in \
        "$SELFHOST_STDERR" \
        "$SELFHOST_STDOUT" \
        "$SELFHOST_STDERR"
    assert_segmented_program_view_in \
        "$SELFHOST_STDERR" \
        "$SELFHOST_STDOUT" \
        "$SELFHOST_STDERR"
    assert_fired_decl_attribution_in \
        "$SELFHOST_STDERR" \
        "$SELFHOST_STDOUT" \
        "$SELFHOST_STDERR"
    assert_lifetime_ledger_in \
        "$SELFHOST_STDERR" \
        "$SELFHOST_STDOUT" \
        "$SELFHOST_STDERR"
    # The selfhost walk's generated imports all target loaded modules and
    # extend the live tables (#8135), so it retires no symbol table; the
    # generated-import fixture covers retired-symbol retention instead.
    profile_rows "$SELFHOST_STDOUT" "$SELFHOST_STDERR" <<'ROWS'
c typecheck.macro.retention_expansion_scratch_creations >= 1
c typecheck.macro.retention_active_generation_rotations >= 1
c typecheck.macro.retention_retired_generation_rotations >= 1
c typecheck.macro.retention_live_symbols_max_bytes >= 1
c typecheck.macro.retention_expansion_scratch_max_bytes >= 1
c typecheck.macro.retention_active_generations_max_bytes >= 1
c typecheck.macro.retention_retired_generations_max_bytes >= 1
c typecheck.macro.retention_generation_arenas_mapped <= 3
ROWS
    SELFHOST_SEGMENT_FILE_FLATTENS=$(profile_counter_value_in \
        "$SELFHOST_STDERR" \
        "typecheck.macro.walk_segment_fallback_file_flattens")
    SELFHOST_MATERIALIZED_SPLICES=$(profile_counter_value_in \
        "$SELFHOST_STDERR" \
        "typecheck.macro.walk_decl_sp_mat_count")
    SELFHOST_INCREMENTAL_IMPORTS=$(profile_counter_value_in \
        "$SELFHOST_STDERR" \
        "typecheck.macro.walk_segment_incremental_imports")
    SELFHOST_SEGMENT_ALIAS_FLATTENS=$(profile_counter_value_in \
        "$SELFHOST_STDERR" \
        "typecheck.macro.walk_segment_fallback_alias_flattens")
    SELFHOST_REGISTRY_INVALIDATIONS=$(profile_counter_value_in \
        "$SELFHOST_STDERR" \
        "typecheck.macro.walk_splice_registry_invalidated")
    # Every materialized generated import takes exactly one path: the file
    # fallback, or the incremental append when it loads nothing new.
    if [ "$((SELFHOST_SEGMENT_FILE_FLATTENS + SELFHOST_INCREMENTAL_IMPORTS))" -ne "$SELFHOST_MATERIALIZED_SPLICES" ] ||
        [ "$SELFHOST_SEGMENT_ALIAS_FLATTENS" -ne "$SELFHOST_REGISTRY_INVALIDATIONS" ]; then
        show_failure_logs "$SELFHOST_STDOUT" "$SELFHOST_STDERR"
        fail "segmented-program fallbacks do not match their conservative paths: file=$SELFHOST_SEGMENT_FILE_FLATTENS incremental=$SELFHOST_INCREMENTAL_IMPORTS materialized=$SELFHOST_MATERIALIZED_SPLICES alias=$SELFHOST_SEGMENT_ALIAS_FLATTENS invalidated=$SELFHOST_REGISTRY_INVALIDATIONS"
    fi
    # The compiler source currently exercises ordinary Decls, generated
    # Modules, and generated-file nominal deltas. All are additive: the CTFE
    # metadata cache builds once, grows when needed, and never rescans the
    # whole source graph for a splice.
    profile_rows "$SELFHOST_STDOUT" "$SELFHOST_STDERR" <<'ROWS'
c typecheck.macro.walk_splice_ctfe_builds = 1
c typecheck.macro.walk_splice_ctfe_cleared = 0
c typecheck.macro.walk_splice_ctfe_cache_unavailable = 0
c typecheck.macro.walk_splice_ctfe_extensions >= 1
# Every marker batch flushes a delta cache plus its unresolved-signature
# index; no tail build or conservative fallback may hide equivalent work.
c typecheck.macro.walk_sp_envbuild_calls = 0
c typecheck.macro.walk_sp_envbuild_alloc_kb = 0
c typecheck.macro.walk_splice_env_fallbacks = 0
c typecheck.macro.walk_sp_reresolve_calls >= 1
c typecheck.macro.walk_splice_env_reresolve_updates >= 1
# The cache-local candidate scan revisits only unresolved signatures.
c typecheck.macro.walk_splice_env_reresolve_candidates >= 1
# A ceiling on re-resolution allocation; it grows with the compiler source.
# The selfhost probe measured 502 KB (Windows target, 506 KB Linux) after
# #11066; the ceiling keeps about 4x headroom.
c typecheck.macro.walk_sp_reresolve_alloc_kb <= 2000
ROWS
    # Inspect the retained reader before its final exact-prefix compaction;
    # measuring only after compaction would hide stranded growth arrays.
    if ! awk -F'|' '
        $1 == "compile-profile" && $2 == "reader.retained.rows" {
            if (state != 0 || $3 <= 0) bad = 1
            rows = $3; state = 1
        }
        $1 == "compile-profile" && $2 == "reader.retained.capacity" {
            if (state != 1 || $3 < rows) bad = 1
            capacity = $3; state = 2
        }
        $1 == "compile-profile" && $2 == "reader.retained.row_bytes" {
            if (state != 2 || $3 <= 0) bad = 1
            width = $3; state = 3
        }
        $1 == "compile-profile" && $2 == "reader.retained.arena_bytes" {
            if (state != 3 || $3 < capacity * width || $3 * 4 > rows * width * 5) bad = 1
            snapshots++; state = 0
        }
        END { exit (bad || state != 0 || snapshots == 0) }
    ' "$SELFHOST_STDERR"; then
        fail "retained reader storage exceeds 1.25 times its live row bytes or has incomplete accounting"
    fi
    # Each ownership boundary exposes used nodes, logical capacity and physical
    # segmentation for both AST pools.
    profile_rows "$SELFHOST_STDOUT" "$SELFHOST_STDERR" <<'ROWS'
has compile-profile|lower.ast_expr_pool.source_load.len|
has compile-profile|lower.ast_expr_pool.source_load.capacity|
has compile-profile|lower.ast_expr_pool.source_load.segments|
has compile-profile|lower.ast_expr_pool.source_load.segment_bytes|
has compile-profile|lower.ast_type_pool.source_load.len|
has compile-profile|lower.ast_type_pool.source_load.capacity|
has compile-profile|lower.ast_type_pool.source_load.segments|
has compile-profile|lower.ast_type_pool.source_load.segment_bytes|
has compile-profile|lower.ast_expr_pool.checked_pool.len|
has compile-profile|lower.ast_expr_pool.checked_pool.capacity|
has compile-profile|lower.ast_expr_pool.checked_pool.segments|
has compile-profile|lower.ast_expr_pool.checked_pool.segment_bytes|
has compile-profile|lower.ast_type_pool.checked_pool.len|
has compile-profile|lower.ast_type_pool.checked_pool.capacity|
has compile-profile|lower.ast_type_pool.checked_pool.segments|
has compile-profile|lower.ast_type_pool.checked_pool.segment_bytes|
has compile-profile|lower.ast_expr_pool.macro_detach.len|
has compile-profile|lower.ast_expr_pool.macro_detach.capacity|
has compile-profile|lower.ast_expr_pool.macro_detach.segments|
has compile-profile|lower.ast_expr_pool.macro_detach.segment_bytes|
has compile-profile|lower.ast_type_pool.macro_detach.len|
has compile-profile|lower.ast_type_pool.macro_detach.capacity|
has compile-profile|lower.ast_type_pool.macro_detach.segments|
has compile-profile|lower.ast_type_pool.macro_detach.segment_bytes|
has compile-profile|lower.ast_expr_pool.retained_reader.len|
has compile-profile|lower.ast_expr_pool.retained_reader.capacity|
has compile-profile|lower.ast_expr_pool.retained_reader.segments|
has compile-profile|lower.ast_expr_pool.retained_reader.segment_bytes|
has compile-profile|lower.ast_type_pool.retained_reader.len|
has compile-profile|lower.ast_type_pool.retained_reader.capacity|
has compile-profile|lower.ast_type_pool.retained_reader.segments|
has compile-profile|lower.ast_type_pool.retained_reader.segment_bytes|
# Arena destruction is a negative live delta; accumulated macro scratch stays
# below 500 MB.
l typecheck.macro_scratch_release >= -500000000
ROWS
    # Last-use pruning only needs lexical bindings.
    BORROW_LIFETIME_SCAN_MAX=$(profile_counter_value_in \
        "$SELFHOST_STDERR" \
        "typecheck.env.borrow_lifetime_scan_max")
    [ "$BORROW_LIFETIME_SCAN_MAX" -le 256 ] ||
        fail "borrow lifetime scan crossed lexical boundary: $BORROW_LIFETIME_SCAN_MAX bindings"
    # Dotted imports revisit module markers thousands of times, so module-local
    # macro and lowering views are reused by module, not rebuilt per marker.
    profile_rows "$SELFHOST_STDOUT" "$SELFHOST_STDERR" <<'ROWS'
c typecheck.env.macro_cache_entries <= 2000000
l lower.name_cache.entries <= 1500000
ROWS
    assert_lower_name_cache_storage_in \
        "$SELFHOST_STDERR" "$SELFHOST_STDOUT" "$SELFHOST_STDERR"
    for cache in module_name_cache module_local_view; do
        cache_lookups=$(profile_live_counter_value_in \
            "$SELFHOST_STDERR" "lower.$cache.lookups") ||
            fail "missing lower.$cache.lookups profile counter"
        cache_hits=$(profile_live_counter_value_in \
            "$SELFHOST_STDERR" "lower.$cache.hits") ||
            fail "missing lower.$cache.hits profile counter"
        cache_entries=$(profile_live_counter_value_in \
            "$SELFHOST_STDERR" "lower.$cache.entries") ||
            fail "missing lower.$cache.entries profile counter"
        [ "$cache_entries" -gt 0 ] ||
            fail "lower.$cache retained no module entries"
        [ "$cache_hits" -gt 0 ] ||
            fail "lower.$cache recorded no repeated-module hits"
        [ "$cache_lookups" -eq "$((cache_hits + cache_entries))" ] ||
            fail "lower.$cache lookup accounting mismatch: lookups=$cache_lookups hits=$cache_hits entries=$cache_entries"
        [ "$cache_entries" -le 1024 ] ||
            fail "lower.$cache retained too many phase entries: $cache_entries"
    done
else
    echo "[compile-profile] selfhost allocation probe SKIPPED (windows-gated)"
fi
}

run_surface_lane() {
    PROFILE_ROWS_FILE="$WORKDIR/profile-rows-surface.txt"
    # This lane takes over the detail build's full-compile slot as soon as
    # PROFILE_BIN links. Its two main.tl compiles remain sequential.
    run_selfhost_probe
    echo "[compile-profile] verify source-mismatched surface fallback"
    surface_fallback source-mismatch target/embedded-stdlib-tlci/source-hash.txt \
        "$(cat target/embedded-stdlib-tlci/source-hash.txt)-mismatch"
}

run_profile_fixtures_b() {
    PROFILE_ROWS_FILE="$WORKDIR/profile-rows-b.txt"
    echo "[compile-profile] alias module name-cache storage"
ALIAS_VIEW_ASM="$WORKDIR/profile-alias-view.s"
ALIAS_VIEW_STDOUT="$WORKDIR/profile-alias-view.stdout"
ALIAS_VIEW_STDERR="$WORKDIR/profile-alias-view.stderr"
run_logged "$ALIAS_VIEW_STDOUT" "$ALIAS_VIEW_STDERR" "profiled alias-module fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/generated_import_alias_scopes.tl \
    -o "$ALIAS_VIEW_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root tests/integration --stdlib-root stdlib --opt-level 1
assert_lower_name_cache_storage_in \
    "$ALIAS_VIEW_STDERR" "$ALIAS_VIEW_STDOUT" "$ALIAS_VIEW_STDERR"

echo "[compile-profile] compile deep string concat fixture"
run_logged "$CONCAT_STDOUT" "$CONCAT_STDERR" "profiled deep string concat fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/string_concat_deep.tl -o "$CONCAT_ASM" \
    --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) --stdlib-root . \
    --stdlib-root stdlib --opt-level 0

# Two 16-leaf trees flatten once each. The first group holds five leaves and
# each carry group adds four, yielding three concat5 calls plus one concat4
# call per tree. These counters make both the traversal and fan-in invariant
# observable without depending on assembly formatting.
profile_rows "$CONCAT_STDOUT" "$CONCAT_STDERR" <<'ROWS'
l lower.string_concat.trees = 2
l lower.string_concat.leaves = 32
l lower.string_concat.runtime_calls = 8
# A program without specialization never creates a pruning name environment.
l lower.name_env.prune_arena_releases = 0
has compile-profile|intern.render_calls|
has compile-profile-detail|intern.phase.render|
has compile-profile-detail|intern.lower_phase.render|
has compile-profile|lower.specialization.structural_keys.created|
has compile-profile|lower.specialization.structural_keys.reused|
has compile-profile|lower.specialization.generated_text.materialized|
has compile-profile|lower.specialization.render.calls|
has compile-profile|lower.specialization.render.cache_hits|
has compile-profile|lower.specialization.render.cache_misses|
ROWS

echo "[compile-profile] compile specialization counter fixture"
run_logged "$SPECIALIZATION_STDOUT" "$SPECIALIZATION_STDERR" "profiled specialization fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/comptime_type_specialization.tl \
    -o "$SPECIALIZATION_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root . --stdlib-root stdlib
profile_rows "$SPECIALIZATION_STDOUT" "$SPECIALIZATION_STDERR" <<'ROWS'
l lower.specialization.structural_keys.created >= 1
# The name environment over the specialized declarations serves pruning only:
# its arena is retired as soon as the reachability walk returns.
l lower.name_env.prune_arena_releases = 1
l lower.specialization.generated_text.materialized = 0
l lower.specialization.render.calls = 1
l lower.specialization.render.cache_hits = 0
l lower.specialization.render.cache_misses = 1
ROWS

# A successful compile must not pay for "did you mean" suggestions. Macro
# operand capture type-probes each operand and drops a failed probe; the stdlib
# format macros below probe operands that only typecheck inside their own
# templates, so this program discards unbound-name errors while compiling
# cleanly. The finalizer runs for each (the fixture reaches the path); none may
# scan the visible names.
DISCARDED_PROBE_SRC="$WORKDIR/discarded-probe.tl"
DISCARDED_PROBE_STDOUT="$WORKDIR/discarded-probe.stdout"
DISCARDED_PROBE_STDERR="$WORKDIR/discarded-probe.stderr"
cat > "$DISCARDED_PROBE_SRC" <<'FIXTURE'
(import stdlib.io)

(define (main) : i64
  (let
    [count : i64 42]
    (begin
      (io.print-format "{}" count)
      (io.println "")
      0)))
FIXTURE
# A recoverable parse error per form. Loading finishes, but the root must
# return before typechecking even the declarations parsed before the limit.
budget_source="$WORKDIR/parse-budget.tl"
printf '%s\n' '(define (unchecked) : i64 missing)' > "$budget_source"
awk 'BEGIN { for (i = 0; i < 60; i++) print "(define)" }' >> "$budget_source"
budget_status=0
run_tracked "$PROFILE_BIN" check "$budget_source" --stdlib-root . --stdlib-root stdlib \
    > "$CHECK_STDOUT" 2> "$CHECK_STDERR" || budget_status=$?
[ "$budget_status" -eq 1 ] || fail "expected parse budget check to exit 1, got $budget_status"
profile_rows "$CHECK_STDOUT" "$CHECK_STDERR" <<'ROWS'
lines 1 error[E0900]
has compile-profile|check.load|
lacks compile-profile|check.typecheck|
lacks compile-profile|typecheck.env.unbound_scans|
ROWS

# A spent typecheck budget visits no later declaration: with --max-errors 2,
# every compiling command builds only two of sixty unbound-name suggestions.
echo "[compile-profile] --max-errors stops the typecheck producer in every compiling command"
budget_dir="$WORKDIR/typecheck-budget"
rm -rf "$budget_dir"
mkdir -p "$budget_dir/pkg/src"
awk 'BEGIN { for (i = 0; i < 60; i++) printf "(define (f%d [v : i64]) : i64\n  (+ v missing_%d))\n", i, i; print "(define (main) : i64\n  0)" }' \
    > "$budget_dir/t60.tl"
cp "$budget_dir/t60.tl" "$budget_dir/pkg/src/main.tl"
printf '(package (name "budget") (version "0.1.0") (kind "bin") (entry "src/main.tl"))\n' > "$budget_dir/pkg/typelisp.pkg"
budget_src="$(batch_path "$budget_dir/t60.tl")"
printf '%s|%s\n' "$budget_src" "$(batch_path "$budget_dir/b1.s")" "$budget_src" "$(batch_path "$budget_dir/b2.s")" > "$budget_dir/compile-batch.txt"
printf '%s\n' "$budget_src" "$budget_src" > "$budget_dir/test-batch.txt"
{
    printf ';# Example.\n;#\n;# ```typelisp\n'
    awk 'BEGIN { for (i = 0; i < 60; i++) printf ";# (define (f%d [v : i64]) : i64 (+ v missing_%d))\n", i, i }'
    printf ';# ```\n(define (main) : i64\n  0)\n'
} > "$budget_dir/doc.tl"
for budget_command in \
    "check t60.tl" \
    "compile t60.tl -o $budget_dir/out.s" \
    "compile --batch $budget_dir/compile-batch.txt" \
    "build t60.tl -o $budget_dir/out$NL_BIN_EXT" \
    "run t60.tl" \
    "test --check t60.tl" \
    "test --check --batch $budget_dir/test-batch.txt" \
    "doc --test doc.tl" \
    "lint t60.tl" \
    "build --manifest-path $budget_dir/pkg/typelisp.pkg"; do
    echo "[compile-profile]   $budget_command --max-errors 2"
    # shellcheck disable=SC2086 # The command row is a word list.
    budget_status=0
    run_tracked_in "$budget_dir" "$PROFILE_BIN" $budget_command --max-errors 2 --stdlib-root "$ROOT" --stdlib-root "$ROOT/stdlib" \
        > "$CHECK_STDOUT" 2> "$CHECK_STDERR" || budget_status=$?
    # Lint reports typecheck errors without failing; every other command fails.
    case $budget_command in
        lint*) ;;
        *) [ "$budget_status" -ne 0 ] || fail "expected '$budget_command --max-errors 2' to fail" ;;
    esac
    profile_rows "$CHECK_STDOUT" "$CHECK_STDERR" <<'ROWS'
c typecheck.env.unbound_scans = 2
ROWS
done

echo "[compile-profile] check discarded operand probes build no unbound-name suggestion"
run_logged "$DISCARDED_PROBE_STDOUT" "$DISCARDED_PROBE_STDERR" "discarded operand probe fixture check failed" \
    "$PROFILE_BIN" check "$DISCARDED_PROBE_SRC" --stdlib-root . --stdlib-root stdlib
profile_rows "$DISCARDED_PROBE_STDOUT" "$DISCARDED_PROBE_STDERR" <<'ROWS'
c typecheck.env.unbound_finalizers >= 1
c typecheck.env.unbound_scans all= 0
ROWS

echo "[compile-profile] check macro detail fixture"
run_logged "$CHECK_STDOUT" "$CHECK_STDERR" "profiled fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_macro_detail.tl \
    --stdlib-root . --stdlib-root stdlib

assert_fired_decl_timing_in "$CHECK_STDERR" "$CHECK_STDOUT" "$CHECK_STDERR"

str_cat_arity_2_line=$(grep -nF \
    "stdlib.str_cat/str-cat arity=2 calls=2" \
    "$CHECK_STDERR" | sed -n '1s/:.*//p')
str_cat_arity_6_line=$(grep -nF \
    "stdlib.str_cat/str-cat arity=6 calls=1" \
    "$CHECK_STDERR" | sed -n '1s/:.*//p')
profile_rows "$CHECK_STDOUT" "$CHECK_STDERR" <<'ROWS'
has compile-profile-detail|typecheck.macro_expand|
has compile-profile|typecheck.macro_materialize|
has stdlib.str_cat/str-cat arity=2 calls=2
has stdlib.str_cat/str-cat arity=6 calls=1
# str-cat's six-plus-operand path delegates packing to the runtime module.
has stdlib.str_cat_runtime/str-cat-pack arity=3
has stdlib.core_macros/and arity=3
has stdlib.core_macros/or arity=2
has stdlib.core_macros/cond arity=4
has compile-profile|typecheck.macro.walk_rewalk_zero_fire_calls|
has compile-profile|typecheck.macro.walk_rewalk_provenance_skips|
has compile-profile|typecheck.macro.walk_hygiene_nodes_reused|
has compile-profile|typecheck.macro.walk_hygiene_nodes_copied|
has compile-profile|typecheck.macro.walk_decl_fire_self_us|
has compile-profile|typecheck.macro.walk_decl_fire_survivor_bytes|
has compile-profile|typecheck.macro.walk_decl_fire_nonoutput_live_bytes|
has compile-profile|typecheck.macro.walk_decl_fire_residual_live_bytes|
has compile-profile|typecheck.macro.walk_decl_fire_source_shared_expr_refs|
has compile-profile|typecheck.macro.walk_decl_generation_rotations|
c typecheck.macro.walk_hygiene_nodes_reused >= 1
c typecheck.macro.walk_rewalk_provenance_skips >= 1
has compile-profile|typecheck.env.binds|
has compile-profile|typecheck.env.lookups|
has compile-profile|typecheck.env.cache_builds|
has compile-profile|typecheck.env.cache_entries|
has compile-profile|typecheck.env.macro_cache_entries|
has compile-profile|typecheck.env.marker_scans|
has compile-profile|typecheck.env.module_local_hits|
has compile-profile|typecheck.env.module_local_misses|
has compile-profile|typecheck.env.scoped_binds|
has compile-profile|typecheck.env.scoped_cache_hits|
has compile-profile|typecheck.env.scoped_cache_misses|
has compile-profile|typecheck.env.scoped_tail_fallbacks|
has compile-profile|typecheck.env.scoped_materializations|
has compile-profile|typecheck.env.scoped_materialized_slots|
has compile-profile|typecheck.env.borrow_lifetime_scans|
has compile-profile|typecheck.env.borrow_lifetime_scan_bindings|
has compile-profile|typecheck.env.borrow_lifetime_scan_max|
has compile-profile|typecheck.env.unbound_finalizers|
has compile-profile|typecheck.env.unbound_scans|
has compile-profile|typecheck.env.unbound_candidate_slots|
has compile-profile|typecheck.env.unbound_visible_candidates|
has compile-profile|typecheck.env.unbound_length_survivors|
has compile-profile|typecheck.env.unbound_edit_evaluations|
has compile-profile|typecheck.resolve.typecheck.ordinary_calls|
has compile-profile|typecheck.resolve.typecheck.concrete_leaf_calls|
has compile-profile|typecheck.resolve.typecheck.concrete_composite_calls|
has compile-profile|typecheck.resolve.typecheck.unresolved_var_calls|
has compile-profile|typecheck.resolve.typecheck.unresolved_varargs_calls|
has compile-profile|typecheck.resolve.typecheck.unresolved_composite_calls|
has compile-profile|typecheck.resolve.typecheck.name_lookup_calls|
has compile-profile|typecheck.resolve.typecheck.name_cache_hits|
has compile-profile|typecheck.resolve.typecheck.name_cache_misses|
has compile-profile|typecheck.resolve.typecheck.type_symbol_probes|
has compile-profile|typecheck.resolve.typecheck.type_handle_lookups|
has compile-profile|typecheck.resolve.typecheck.type_handle_cache_hits|
has compile-profile|typecheck.resolve.typecheck.type_handle_cache_misses|
has compile-profile|typecheck.resolve.typecheck.type_handle_symbol_probes|
has compile-profile|typecheck.resolve.typecheck.type_handle_resolver_lookups|
has compile-profile|typecheck.resolve.typecheck.type_handle_nominal_lifetime_lookups|
has compile-profile|typecheck.resolve.typecheck.type_handle_constructor_lookups|
has compile-profile|typecheck.resolve.typecheck.type_handle_aggregate_layout_lookups|
has compile-profile|typecheck.resolve.typecheck.type_handle_move_kind_lookups|
has compile-profile|typecheck.resolve.typecheck.type_handle_qualified_owner_lookups|
has compile-profile|typecheck.resolve.typecheck.type_handle_lazy_unique_lookups|
# Ordinary calls are classified; name lookups and type handles are hits or
# misses, each miss one symbol probe; every type-handle lookup has a caller.
sum typecheck.resolve.typecheck.ordinary_calls = typecheck.resolve.typecheck.concrete_leaf_calls + typecheck.resolve.typecheck.concrete_composite_calls + typecheck.resolve.typecheck.unresolved_var_calls + typecheck.resolve.typecheck.unresolved_varargs_calls + typecheck.resolve.typecheck.unresolved_composite_calls
sum typecheck.resolve.typecheck.name_lookup_calls = typecheck.resolve.typecheck.name_cache_hits + typecheck.resolve.typecheck.name_cache_misses
sum typecheck.resolve.typecheck.name_cache_misses = typecheck.resolve.typecheck.type_symbol_probes
sum typecheck.resolve.typecheck.type_handle_lookups = typecheck.resolve.typecheck.type_handle_cache_hits + typecheck.resolve.typecheck.type_handle_cache_misses
sum typecheck.resolve.typecheck.type_handle_cache_misses = typecheck.resolve.typecheck.type_handle_symbol_probes
sum typecheck.resolve.typecheck.type_handle_lookups = typecheck.resolve.typecheck.type_handle_resolver_lookups + typecheck.resolve.typecheck.type_handle_nominal_lifetime_lookups + typecheck.resolve.typecheck.type_handle_constructor_lookups + typecheck.resolve.typecheck.type_handle_aggregate_layout_lookups + typecheck.resolve.typecheck.type_handle_move_kind_lookups + typecheck.resolve.typecheck.type_handle_qualified_owner_lookups + typecheck.resolve.typecheck.type_handle_lazy_unique_lookups
c typecheck.resolve.typecheck.type_handle_resolver_lookups >= 1
c typecheck.resolve.typecheck.type_handle_nominal_lifetime_lookups >= 1
c typecheck.resolve.typecheck.type_handle_constructor_lookups >= 1
c typecheck.resolve.typecheck.type_handle_cache_hits >= 1
c typecheck.resolve.typecheck.concrete_composite_calls >= 1
c typecheck.resolve.typecheck.unresolved_var_calls >= 1
has compile-profile|typecheck.macro.generated_module_materializations|
has compile-profile|typecheck.macro.generated_decl_checks|
has compile-profile|typecheck.macro.generated_module_memo_hits|
has compile-profile|typecheck.macro.generated_module_catalog_builds|
has compile-profile|typecheck.macro.generated_module_catalog_hits|
has compile-profile|typecheck.macro.generated_module_catalog_validations|
has compile-profile|typecheck.macro.live_rebuilds|
has compile-profile|typecheck.macro.live_reuses|
has compile-profile|typecheck.macro.live_registry_rebuilds|
has compile-profile|typecheck.macro.live_registry_reuses|
has compile-profile|typecheck.macro.stdlib_tlci_catalog_hits|
has compile-profile|typecheck.macro.stdlib_tlci_catalog_misses|
has compile-profile|typecheck.macro.stdlib_tlci_load_failures|
has compile-profile|typecheck.macro.stdlib_tlci_interpreted_fallbacks|
has compile-profile|typecheck.macro.stdlib_source_interpreted|
has compile-profile|typecheck.macro.stdlib_tlci_native_expr_results|
has compile-profile|typecheck.macro.stdlib_tlci_direct_expr_results|
has compile-profile|typecheck.macro.stdlib_tlci_direct_shell_env_folds|
has compile-profile|typecheck.macro.stdlib_tlci_native_module_results|
has compile-profile|typecheck.macro.stdlib_tlci_native_decls_results|
has compile-profile|typecheck.macro.stdlib_tlci_entry_resolution_us|
has compile-profile|typecheck.macro.stdlib_tlci_entry_resolution_calls|
has compile-profile|typecheck.macro.stdlib_tlci_entry_invoke_us|
has compile-profile|typecheck.macro.stdlib_tlci_entry_invoke_calls|
has compile-profile|typecheck.macro.stdlib_tlci_shell_learns|
has compile-profile|typecheck.macro.stdlib_tlci_shell_cache_hits|
has compile-profile|typecheck.macro.walk_direct_marshal_us|
has compile-profile|typecheck.macro.walk_direct_marshal_calls|
has compile-profile|typecheck.macro.walk_direct_marshal_alloc_kb|
has compile-profile|typecheck.macro.walk_direct_marshal_live_kb|
# The repo's stdlib is content-identical to the embedded payload, so the
# catalog dispatches natively on both hosts.
c typecheck.macro.stdlib_tlci_catalog_hits >= 1
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
c typecheck.macro.stdlib_tlci_direct_expr_results >= 1
c typecheck.macro.walk_direct_marshal_calls >= 1
c typecheck.macro.stdlib_tlci_catalog_misses = 0
c typecheck.macro.stdlib_source_interpreted = 0
# Macro expansion is a single demand-driven pass (no fixed-point loop).
lacks typecheck.macro.fixed_point_
has compile-profile|typecheck.reinfer.move.call_func|
has compile-profile|typecheck.reinfer.borrow.call_arg.calls|
has compile-profile|typecheck.body_fact.move.call_func.hits|
has compile-profile|typecheck.body_fact.move.call_func.misses|
has compile-profile|typecheck.body_fact.borrow.call_func.hits|
has compile-profile|typecheck.body_fact.borrow.call_func.misses|
ROWS
[ "$str_cat_arity_2_line" -lt "$str_cat_arity_6_line" ] ||
    fail "macro profile detail rows lost deterministic first-seen order"
# Direct capture owns one declared-parameter-sized operand array per call: at
# most 1.25 KiB per call.
DIRECT_MARSHAL_CALLS=$(profile_counter_value_in \
    "$CHECK_STDERR" \
    "typecheck.macro.walk_direct_marshal_calls")
DIRECT_MARSHAL_ALLOC_KB=$(profile_counter_value_in \
    "$CHECK_STDERR" \
    "typecheck.macro.walk_direct_marshal_alloc_kb")
if [ $((DIRECT_MARSHAL_ALLOC_KB * 4)) -gt $((DIRECT_MARSHAL_CALLS * 5)) ]; then
    show_failure_logs "$CHECK_STDOUT" "$CHECK_STDERR"
    fail "direct marshal storage exceeded 1.25 KiB per call: ${DIRECT_MARSHAL_ALLOC_KB} KiB / ${DIRECT_MARSHAL_CALLS} calls"
fi

echo "[compile-profile] verify embedded stdlib tlci routing and differential output"
mkdir -p "$STDLIB_TLCI_DIR"
if ! run_tracked_in "$STDLIB_TLCI_DIR" \
    "$PROFILE_BIN" compile "$ROOT/tests/integration/array_qualified_macros.tl" \
    -o "$STDLIB_TLCI_EMBEDDED_ASM" \
    --target "$NL_BOOTSTRAP_TARGET" \
    $(native_target_cfg_args) \
    > "$STDLIB_TLCI_EMBEDDED_STDOUT" 2> "$STDLIB_TLCI_EMBEDDED_STDERR"; then
    show_failure_logs "$STDLIB_TLCI_EMBEDDED_STDOUT" "$STDLIB_TLCI_EMBEDDED_STDERR"
    fail "embedded stdlib tlci routing fixture compile failed"
fi
if ! run_tracked_in "$STDLIB_TLCI_DIR" \
    "$PROFILE_BIN" compile "$ROOT/tests/integration/array_qualified_macros.tl" \
    -o "$STDLIB_TLCI_SOURCE_ASM" \
    --target "$NL_BOOTSTRAP_TARGET" \
    $(native_target_cfg_args) \
    --stdlib-root "$ROOT/stdlib" \
    > "$STDLIB_TLCI_SOURCE_STDOUT" 2> "$STDLIB_TLCI_SOURCE_STDERR"; then
    show_failure_logs "$STDLIB_TLCI_SOURCE_STDOUT" "$STDLIB_TLCI_SOURCE_STDERR"
    fail "source stdlib routing fixture compile failed"
fi
profile_rows "$STDLIB_TLCI_EMBEDDED_STDOUT" "$STDLIB_TLCI_EMBEDDED_STDERR" <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits >= 1
c typecheck.macro.stdlib_tlci_catalog_misses = 0
c typecheck.macro.stdlib_tlci_load_failures = 0
# Every cataloged macro in this fixture commits natively; assert the
# dispatches instead of a fallback count.
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
ROWS
embedded_native_expr=$(profile_counter_value_in \
    "$STDLIB_TLCI_EMBEDDED_STDERR" \
    "typecheck.macro.stdlib_tlci_native_expr_results")
embedded_direct_expr=$(profile_counter_value_in \
    "$STDLIB_TLCI_EMBEDDED_STDERR" \
    "typecheck.macro.stdlib_tlci_direct_expr_results")
if [ "$embedded_direct_expr" -ne "$embedded_native_expr" ]; then
    fail "embedded expression commits bypassed direct capture: native=$embedded_native_expr direct=$embedded_direct_expr"
fi
# A pristine stdlib root is content-identical to the embedded payload, so
# the catalog dispatches for it too; the byte-parity requirement below is
# the contract that matters.
profile_rows "$STDLIB_TLCI_SOURCE_STDOUT" "$STDLIB_TLCI_SOURCE_STDERR" <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits >= 1
ROWS
if ! cmp -s "$STDLIB_TLCI_EMBEDDED_ASM" "$STDLIB_TLCI_SOURCE_ASM"; then
    diff -u "$STDLIB_TLCI_SOURCE_ASM" "$STDLIB_TLCI_EMBEDDED_ASM" >&2 || true
    fail "embedded and source stdlib routing changed generated assembly"
fi

# A modified stdlib root must keep every one of its modules on source
# interpretation (the catalog may never shadow user stdlib), and a
# comment-only modification must still produce byte-identical output.
echo "[compile-profile] verify modified stdlib root stands the catalog down"
STDLIB_TLCI_MODIFIED_DIR="$STDLIB_TLCI_DIR/modified-root"
STDLIB_TLCI_MODIFIED_ASM="$STDLIB_TLCI_DIR/modified.s"
STDLIB_TLCI_MODIFIED_STDOUT="$STDLIB_TLCI_DIR/modified.stdout"
STDLIB_TLCI_MODIFIED_STDERR="$STDLIB_TLCI_DIR/modified.stderr"
rm -rf "$STDLIB_TLCI_MODIFIED_DIR"
mkdir -p "$STDLIB_TLCI_MODIFIED_DIR/stdlib"
for f in "$ROOT"/stdlib/*.tl; do
    { cat "$f"; echo ";; provenance-control-comment"; } \
        > "$STDLIB_TLCI_MODIFIED_DIR/stdlib/$(basename "$f")"
done
if ! run_tracked_in "$STDLIB_TLCI_MODIFIED_DIR" \
    "$PROFILE_BIN" compile "$ROOT/tests/integration/array_qualified_macros.tl" \
    -o "$STDLIB_TLCI_MODIFIED_ASM" \
    --target "$NL_BOOTSTRAP_TARGET" \
    $(native_target_cfg_args) \
    --stdlib-root stdlib \
    > "$STDLIB_TLCI_MODIFIED_STDOUT" 2> "$STDLIB_TLCI_MODIFIED_STDERR"; then
    show_failure_logs "$STDLIB_TLCI_MODIFIED_STDOUT" "$STDLIB_TLCI_MODIFIED_STDERR"
    fail "modified stdlib routing fixture compile failed"
fi
profile_rows "$STDLIB_TLCI_MODIFIED_STDOUT" "$STDLIB_TLCI_MODIFIED_STDERR" <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
c typecheck.macro.stdlib_source_interpreted >= 1
ROWS
if ! cmp -s "$STDLIB_TLCI_EMBEDDED_ASM" "$STDLIB_TLCI_MODIFIED_ASM"; then
    diff -u "$STDLIB_TLCI_EMBEDDED_ASM" "$STDLIB_TLCI_MODIFIED_ASM" >&2 || true
    fail "comment-modified stdlib root changed generated assembly"
fi

# Route differentials: a fixture compiled through the embedded native catalog
# (from $STDLIB_TLCI_DIR) and through source interpretation of the
# comment-modified root must produce the same assembly, with the named macros
# on the native route; the image census alone cannot catch a callback that
# returns the wrong syntax. A route's outputs are
# $STDLIB_TLCI_DIR/LABEL-{embedded,interpreted}.{s,stdout,stderr}.

# route_run NAME DIR COMMAND SOURCE ARGS...: run the profile compiler's
# COMMAND on SOURCE from DIR (compile writes $STDLIB_TLCI_DIR/NAME.s); the
# status is left in route_status.
route_run() {
    _rr_out=$STDLIB_TLCI_DIR/$1
    _rr_dir=$2
    _rr_command=$3
    _rr_source=$4
    shift 4
    if [ "$_rr_command" = compile ]; then
        set -- -o "$_rr_out.s" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) "$@"
    fi
    route_status=0
    run_tracked_in "$_rr_dir" "$PROFILE_BIN" "$_rr_command" "$_rr_source" "$@" \
        > "$_rr_out.stdout" 2> "$_rr_out.stderr" || route_status=$?
}

# route_pair LABEL SOURCE: both routes compile SOURCE to the same assembly.
route_pair() {
    for _rp_route in embedded interpreted; do
        if [ "$_rp_route" = embedded ]; then
            route_run "$1-embedded" "$STDLIB_TLCI_DIR" compile "$2"
        else
            route_run "$1-interpreted" "$STDLIB_TLCI_MODIFIED_DIR" compile "$2" --stdlib-root stdlib
        fi
        [ "$route_status" -eq 0 ] || {
            show_failure_logs "$STDLIB_TLCI_DIR/$1-$_rp_route.stdout" "$STDLIB_TLCI_DIR/$1-$_rp_route.stderr"
            fail "$_rp_route $1 fixture compile failed"
        }
    done
    if ! cmp -s "$STDLIB_TLCI_DIR/$1-embedded.s" "$STDLIB_TLCI_DIR/$1-interpreted.s"; then
        diff -u "$STDLIB_TLCI_DIR/$1-interpreted.s" "$STDLIB_TLCI_DIR/$1-embedded.s" >&2 || true
        fail "native and interpreted $1 expansions differ"
    fi
}

# route_rows LABEL ROUTE < ROWS: profile_rows over one route's stderr.
route_rows() {
    profile_rows "$STDLIB_TLCI_DIR/$1-$2.stdout" "$STDLIB_TLCI_DIR/$1-$2.stderr"
}

# route_reject LABEL SOURCE: both routes reject SOURCE under `check`; the
# diagnostics without profile rows are LABEL-{embedded,interpreted}.text.
route_reject() {
    route_run "$1-embedded" "$STDLIB_TLCI_DIR" check "$2"
    [ "$route_status" -ne 0 ] || fail "embedded route accepted rejected $1 fixture"
    route_run "$1-interpreted" "$STDLIB_TLCI_MODIFIED_DIR" check "$2" --stdlib-root stdlib
    [ "$route_status" -ne 0 ] || fail "interpreted route accepted rejected $1 fixture"
    for _rj_route in embedded interpreted; do
        grep -v 'compile-profile' "$STDLIB_TLCI_DIR/$1-$_rj_route.stderr" \
            > "$STDLIB_TLCI_DIR/$1-$_rj_route.text" || true
    done
}

# route_same LABEL SUFFIX: LABEL-embedded.SUFFIX and LABEL-interpreted.SUFFIX
# are identical.
route_same() {
    if ! cmp -s "$STDLIB_TLCI_DIR/$1-embedded.$2" "$STDLIB_TLCI_DIR/$1-interpreted.$2"; then
        diff -u "$STDLIB_TLCI_DIR/$1-interpreted.$2" "$STDLIB_TLCI_DIR/$1-embedded.$2" >&2 || true
        fail "native and interpreted $1 $2 differ"
    fi
}

# route_native_exit LABEL: the embedded route's program links and exits 42.
route_native_exit() {
    _rn=$STDLIB_TLCI_DIR/$1-embedded
    if ! assemble_and_link "$PROFILE_BIN" "$1-native" "$_rn.s" "$_rn.$NL_OBJ_EXT" "$_rn$NL_BIN_EXT" \
        >> "$_rn.stdout" 2>> "$_rn.stderr"; then
        show_failure_logs "$_rn.stdout" "$_rn.stderr"
        fail "native $1 fixture link failed"
    fi
    _rn_status=0
    run_tracked "$_rn$NL_BIN_EXT" >> "$_rn.stdout" 2>> "$_rn.stderr" || _rn_status=$?
    [ "$_rn_status" -eq 42 ] || {
        show_failure_logs "$_rn.stdout" "$_rn.stderr"
        fail "native $1 fixture expected exit 42, got $_rn_status"
    }
}

# verify_residual_route LABEL SOURCE IDENTITY...: the route pair, with every
# IDENTITY expanded on the native route and no catalog miss.
verify_residual_route() {
    _vr_label=$1
    route_pair "$1" "$2"
    shift 2
    route_rows "$_vr_label" embedded <<'ROWS'
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
c typecheck.macro.stdlib_tlci_catalog_misses = 0
ROWS
    route_rows "$_vr_label" interpreted <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
ROWS
    for _vr_identity do
        printf 'has %s arity=\n' "$_vr_identity"
    done | route_rows "$_vr_label" embedded
}

echo "[compile-profile] verify for residual routing differential"
verify_residual_route for-residual "$ROOT/tests/integration/for_macro.tl" \
    stdlib.core_macros/for
# `for` validates the iterator protocol before it builds syntax.
route_reject for-diagnostic "$ROOT/stdlib/tests/core_macros_for_missing_protocol.tl"
profile_rows "$STDLIB_TLCI_DIR/for-diagnostic-embedded.stdout" "$STDLIB_TLCI_DIR/for-diagnostic-embedded.stderr" \
    "$STDLIB_TLCI_DIR/for-diagnostic-embedded.text" <<'ROWS'
has is missing protocol function
ROWS
route_same for-diagnostic text

echo "[compile-profile] verify vector residual routing differential"
verify_residual_route vector-full-residual "$ROOT/tests/integration/compile_profile_vector_full.tl" \
    stdlib.vector/vector
verify_residual_route vector-core-residual "$ROOT/tests/integration/compile_profile_vector_core.tl" \
    stdlib.vector/vector
# The borrowed TextBuf family is the production consumer of unresolved
# lifetime-parameterized nominal type templates.
verify_residual_route text-buf-borrowed-lifetime-residual "$ROOT/tests/integration/stdlib_text_buf.tl" \
    stdlib.text_buf_borrowed/borrowed
# The module generator's malformed-capability diagnostic on both routes. Native
# callback diagnostics are anchored at the invocation; the interpreted route can
# keep a transformer-expression primary span, so the headlines must match and
# both must name the invocation.
route_reject vector-diagnostic "$ROOT/tests/safety/vector_invalid_capability_reject.tl"
for vector_route in embedded interpreted; do
    profile_rows "$STDLIB_TLCI_DIR/vector-diagnostic-$vector_route.stdout" \
        "$STDLIB_TLCI_DIR/vector-diagnostic-$vector_route.stderr" \
        "$STDLIB_TLCI_DIR/vector-diagnostic-$vector_route.text" <<'ROWS'
has vector: optional capability must be bare `core`
has in expansion of macro `stdlib.vector/vector` invoked here
ROWS
    head -n 1 "$STDLIB_TLCI_DIR/vector-diagnostic-$vector_route.text" \
        > "$STDLIB_TLCI_DIR/vector-diagnostic-$vector_route.headline"
done
route_same vector-diagnostic headline

echo "[compile-profile] verify json/serialize residual routing differential"
verify_residual_route serialize-json-residual "$ROOT/tests/integration/stdlib_serialize_json.tl" \
    stdlib.json/decode-int \
    stdlib.serialize/encode-value \
    stdlib.serialize/decode-value \
    stdlib.serialize/decode-field \
    stdlib.serialize/enum-source-import \
    stdlib.serialize/nested-import-for-type \
    stdlib.serialize/encode-tuple-elements \
    stdlib.serialize/decode-tuple-items \
    stdlib.serialize/encode-enum-payload-elements \
    stdlib.serialize/decode-enum-payload-items \
    stdlib.serialize/nested-imports-for-tuple \
    stdlib.serialize/nested-imports-for-enum-payloads

# Every operand-count arm of the public concatenator, with its runtime rows
# and no native-route fallback; the native result must also run.
echo "[compile-profile] verify public str-cat arity routing differential"
route_pair str-cat-arities "$ROOT/tests/integration/str_cat_native_arities.tl"
route_rows str-cat-arities embedded <<'ROWS'
has stdlib.str_cat/str-cat arity=0
has stdlib.str_cat_runtime/str-cat-scoped arity=0
has stdlib.str_cat/str-cat arity=1
has stdlib.str_cat_runtime/str-cat-scoped arity=1
has stdlib.str_cat/str-cat arity=2
has stdlib.str_cat_runtime/str-cat-scoped arity=2
has stdlib.str_cat/str-cat arity=5
has stdlib.str_cat_runtime/str-cat-scoped arity=5
has stdlib.str_cat/str-cat arity=6
has stdlib.str_cat_runtime/str-cat-scoped arity=6
has stdlib.str_cat/str-cat arity=8
has stdlib.str_cat_runtime/str-cat-scoped arity=8
has stdlib.str_cat_runtime/str-cat-pack arity=3
c typecheck.macro.stdlib_tlci_native_dispatches >= 6
c typecheck.macro.stdlib_tlci_catalog_misses = 0
c typecheck.macro.stdlib_tlci_load_failures = 0
c typecheck.macro.stdlib_tlci_interpreted_fallbacks = 0
ROWS
route_rows str-cat-arities interpreted <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
ROWS
route_native_exit str-cat-arities

# The scoped concatenator's fixed arities, by bytes and by behavior.
echo "[compile-profile] verify scoped str-cat routing differential"
route_pair scoped-cat "$ROOT/tests/integration/str_cat_scoped_region.tl"
route_rows scoped-cat embedded <<'ROWS'
has stdlib.str_cat_runtime/str-cat-scoped arity=2
has stdlib.str_cat_runtime/str-cat-scoped arity=3
has stdlib.str_cat_runtime/str-cat-scoped arity=4
has stdlib.str_cat_runtime/str-cat-scoped arity=5
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
c typecheck.macro.stdlib_tlci_interpreted_fallbacks = 0
ROWS
route_rows scoped-cat interpreted <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
ROWS
route_native_exit scoped-cat

# The template node kinds the json/serialize/text_buf/math hooks use: `return`,
# `box`/`deref`, dotted `set!` places and float literals inside quasiquotes.
# text_buf_family.owned commits a Decls result through the mapped image.
echo "[compile-profile] verify template node kind routing differential"
route_pair template-nodes "$ROOT/tests/integration/tlci_native_template_nodes.tl"
route_rows template-nodes embedded <<'ROWS'
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
has stdlib.text_buf/append! arity=2
c typecheck.macro.stdlib_tlci_interpreted_fallbacks = 0
c typecheck.macro.stdlib_tlci_native_decls_results >= 1
ROWS
route_rows template-nodes interpreted <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
ROWS

# The modified root reached by a non-`stdlib` path spelling, from a working
# directory without a `stdlib/` fallback, still typechecks the root's own
# modules against that root's core-macros prelude.
route_run pathroot "$STDLIB_TLCI_DIR" compile "$ROOT/tests/integration/array_qualified_macros.tl" \
    --stdlib-root modified-root/stdlib
[ "$route_status" -eq 0 ] || {
    show_failure_logs "$STDLIB_TLCI_DIR/pathroot.stdout" "$STDLIB_TLCI_DIR/pathroot.stderr"
    fail "path-spelled modified stdlib root failed to typecheck"
}
profile_rows "$STDLIB_TLCI_DIR/pathroot.stdout" "$STDLIB_TLCI_DIR/pathroot.stderr" <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
c typecheck.macro.stdlib_source_interpreted >= 1
ROWS
if ! cmp -s "$STDLIB_TLCI_EMBEDDED_ASM" "$STDLIB_TLCI_DIR/pathroot.s"; then
    diff -u "$STDLIB_TLCI_EMBEDDED_ASM" "$STDLIB_TLCI_DIR/pathroot.s" >&2 || true
    fail "path-spelled modified stdlib root changed generated assembly"
fi

# Index folds that stop early, repeat or reverse still compile and run; only a
# route differential catches them. Both folds must fire.
echo "[compile-profile] verify tlci index-fold route differential"
route_pair folds "$ROOT/tests/integration/tlci_native_index_folds.tl"
route_rows folds embedded <<'ROWS'
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
c typecheck.macro.stdlib_tlci_catalog_misses = 0
has stdlib.str_cat_runtime/str-cat-pack arity=3
has stdlib.fs/path-join-fold arity=3
ROWS
route_rows folds interpreted <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
ROWS

# Computed string-dispatch scrutinees pick an arm inside the native entry, so a
# wrong probe result silently selects another expansion.
echo "[compile-profile] verify computed scrutinee routing differential"
route_pair scrutinee "$ROOT/tests/integration/tlci_native_computed_scrutinee.tl"
route_rows scrutinee embedded <<'ROWS'
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
ROWS
route_rows scrutinee interpreted <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
ROWS

# Definition-site aliases retained only in a lazy surface summary must survive
# another import loading the shared dependency first (json-first is the
# failure ordering).
echo "[compile-profile] verify lazy macro definition import order"
while IFS=$TAB read -r import_order primary; do
    route_run "import-order-$import_order" "$STDLIB_TLCI_DIR" compile \
        "$ROOT/$primary"
    [ "$route_status" -eq 0 ] || {
        show_failure_logs "$STDLIB_TLCI_DIR/import-order-$import_order.stdout" \
            "$STDLIB_TLCI_DIR/import-order-$import_order.stderr"
        fail "lazy macro definition import-order fixture $import_order failed"
    }
done < "$WORKDIR/import-order.tsv"
if ! cmp -s "$STDLIB_TLCI_DIR/import-order-repro.s" "$STDLIB_TLCI_DIR/import-order-format_first.s"; then
    diff -u "$STDLIB_TLCI_DIR/import-order-format_first.s" "$STDLIB_TLCI_DIR/import-order-repro.s" >&2 || true
    fail "import order changed lazy macro definition-context assembly"
fi

# `stdlib.hash/hash` generates its module in the wildcard arm of a type-kind
# match; a wrong module name or dropped declaration still compiles and runs.
# It is a real source-lowered Module result.
echo "[compile-profile] verify tlci wildcard-arm route differential"
route_pair wildcard "$ROOT/tests/integration/tlci_native_wildcard_arms.tl"
route_rows wildcard embedded <<'ROWS'
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
c typecheck.macro.stdlib_tlci_native_module_results >= 1
has stdlib.hash/hash arity=1
has stdlib.hash/inline-hash arity=3
has stdlib.eq/inline-eq arity=3
ROWS
route_rows wildcard interpreted <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
ROWS

# `stdlib.format/format` scans the template at comptime, then `format-expand`
# and `format-expand-call` bind the plan; an off-by-one still compiles and runs.
echo "[compile-profile] verify tlci format-scanner route differential"
route_pair format "$ROOT/tests/integration/tlci_native_format_scanner.tl"
route_rows format embedded <<'ROWS'
c typecheck.macro.stdlib_tlci_native_dispatches >= 1
has stdlib.format/format arity=
has stdlib.format/format-expand arity=
has stdlib.format/format-expand-call arity=
ROWS
route_rows format interpreted <<'ROWS'
c typecheck.macro.stdlib_tlci_catalog_hits = 0
ROWS

# The scanner's rejection paths are reported by the macro itself; compare the
# rendered diagnostics, not just the exit status.
echo "[compile-profile] verify tlci format-scanner diagnostic differential"
FMT_DIAG_DIR="$STDLIB_TLCI_DIR/format-diagnostics"
rm -rf "$FMT_DIAG_DIR"
mkdir -p "$FMT_DIAG_DIR"
cat > "$FMT_DIAG_DIR/unmatched-open.tl" <<'FIXTURE'
(import stdlib.format)
(import stdlib.io)
(define (main) : i64
  (begin (io.print-format "{}" (format.format "a{")) 0))
FIXTURE
cat > "$FMT_DIAG_DIR/too-few-arguments.tl" <<'FIXTURE'
(import stdlib.format)
(import stdlib.io)
(define one : i64 1)
(define (main) : i64
  (begin (io.print-format "{}" (format.format "{} {}" one)) 0))
FIXTURE
cat > "$FMT_DIAG_DIR/too-many-arguments.tl" <<'FIXTURE'
(import stdlib.format)
(import stdlib.io)
(define one : i64 1)
(define two : i64 2)
(define (main) : i64
  (begin (io.print-format "{}" (format.format "{}" one two)) 0))
FIXTURE
cat > "$FMT_DIAG_DIR/unmatched-close.tl" <<'FIXTURE'
(import stdlib.format)
(import stdlib.io)
(define (main) : i64
  (begin (io.print-format "{}" (format.format "a}b")) 0))
FIXTURE
cat > "$FMT_DIAG_DIR/non-literal-template.tl" <<'FIXTURE'
(import stdlib.format)
(import stdlib.io)
(define template : String "{}")
(define (main) : i64
  (begin (io.print-format "{}" (format.format template 1)) 0))
FIXTURE
for fmt_case in unmatched-open too-few-arguments too-many-arguments \
    unmatched-close non-literal-template; do
    route_reject "format-$fmt_case" "$FMT_DIAG_DIR/$fmt_case.tl"
    grep -q 'format: ' "$STDLIB_TLCI_DIR/format-$fmt_case-embedded.text" || {
        show_failure_logs "$STDLIB_TLCI_DIR/format-$fmt_case-embedded.stdout" \
            "$STDLIB_TLCI_DIR/format-$fmt_case-embedded.text"
        fail "embedded route reported no format diagnostic for $fmt_case"
    }
    route_same "format-$fmt_case" text
done

echo "[compile-profile] compare compact and full canonical vector modules"
run_logged "$VECTOR_CORE_STDOUT" "$VECTOR_CORE_STDERR" "profiled compact vector fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_vector_core.tl \
    --stdlib-root . --stdlib-root stdlib
run_logged "$VECTOR_FULL_STDOUT" "$VECTOR_FULL_STDERR" "profiled full vector fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_vector_full.tl \
    --stdlib-root . --stdlib-root stdlib

profile_rows "$VECTOR_CORE_STDOUT" "$VECTOR_CORE_STDERR" <<'ROWS'
has stdlib.vector/vector arity=2 calls=1
ROWS
profile_rows "$VECTOR_FULL_STDOUT" "$VECTOR_FULL_STDERR" <<'ROWS'
has stdlib.vector/vector arity=1 calls=1
ROWS

VECTOR_CORE_MACRO_ALLOC=$(awk -F'|' \
    '$1 == "compile-profile" && $2 == "typecheck.macro_walk" { print $4 }' \
    "$VECTOR_CORE_STDERR")
VECTOR_FULL_MACRO_ALLOC=$(awk -F'|' \
    '$1 == "compile-profile" && $2 == "typecheck.macro_walk" { print $4 }' \
    "$VECTOR_FULL_STDERR")
case "$VECTOR_CORE_MACRO_ALLOC:$VECTOR_FULL_MACRO_ALLOC" in
    *[!0-9:]* | :* | *:)
        show_failure_logs "$VECTOR_CORE_STDOUT" "$VECTOR_CORE_STDERR"
        show_failure_logs "$VECTOR_FULL_STDOUT" "$VECTOR_FULL_STDERR"
        fail "could not parse vector macro-walk allocation counters"
        ;;
esac
VECTOR_MACRO_ALLOC_SAVINGS=$((VECTOR_FULL_MACRO_ALLOC - VECTOR_CORE_MACRO_ALLOC))
if [ "$VECTOR_MACRO_ALLOC_SAVINGS" -lt 250000 ]; then
    show_failure_logs "$VECTOR_CORE_STDOUT" "$VECTOR_CORE_STDERR"
    show_failure_logs "$VECTOR_FULL_STDOUT" "$VECTOR_FULL_STDERR"
    fail "compact vector macro-walk savings regressed: core=$VECTOR_CORE_MACRO_ALLOC full=$VECTOR_FULL_MACRO_ALLOC savings=$VECTOR_MACRO_ALLOC_SAVINGS"
fi
echo "[compile-profile] vector macro-walk allocation core=$VECTOR_CORE_MACRO_ALLOC full=$VECTOR_FULL_MACRO_ALLOC savings=$VECTOR_MACRO_ALLOC_SAVINGS"

echo "[compile-profile] compare one and five compact vector identities"
run_logged "$VECTOR_ONE_STDOUT" "$VECTOR_ONE_STDERR" "profiled one-vector fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/compile_profile_vector_one_core.tl \
    -o "$VECTOR_ONE_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root . --stdlib-root stdlib --opt-level 1
run_logged "$VECTOR_FIVE_STDOUT" "$VECTOR_FIVE_STDERR" "profiled five-vector fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/compile_profile_vector_five_core.tl \
    -o "$VECTOR_FIVE_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root . --stdlib-root stdlib --opt-level 1

profile_rows "$VECTOR_ONE_STDOUT" "$VECTOR_ONE_STDERR" <<'ROWS'
c typecheck.macro.generated_module_materializations = 1
c typecheck.macro.generated_module_memo_hits = 0
# Every compact scalar vector identity checks all seventeen generated
# declarations, including the shared slot allocator, `zeroed` and the two
# public place macros.
c typecheck.macro.generated_decl_checks = 17
ROWS
profile_rows "$VECTOR_FIVE_STDOUT" "$VECTOR_FIVE_STDERR" <<'ROWS'
c typecheck.macro.generated_module_materializations = 5
c typecheck.macro.generated_module_memo_hits = 0
c typecheck.macro.generated_decl_checks = 85
# The initial table build is the only whole-program symbol/registry build;
# every generated vector module extends the live tables at their logical end.
c typecheck.macro.live_rebuilds = 1
c typecheck.macro.live_reuses = 5
c typecheck.macro.live_registry_reuses = 5
ROWS
VECTOR_ONE_DECL_CHECKS=$(profile_counter_value_in \
    "$VECTOR_ONE_STDERR" \
    "typecheck.macro.generated_decl_checks")
VECTOR_FIVE_DECL_CHECKS=$(profile_counter_value_in \
    "$VECTOR_FIVE_STDERR" \
    "typecheck.macro.generated_decl_checks")

# Generated vector Modules and their marker imports are append-only. They split
# the active segment and publish declaration deltas, but must never request an
# intermediate whole-program view.
assert_segmented_program_view_in \
    "$VECTOR_ONE_STDERR" \
    "$VECTOR_ONE_STDOUT" \
    "$VECTOR_ONE_STDERR"
assert_segmented_program_view_in \
    "$VECTOR_FIVE_STDERR" \
    "$VECTOR_FIVE_STDOUT" \
    "$VECTOR_FIVE_STDERR"
profile_rows "$VECTOR_FIVE_STDOUT" "$VECTOR_FIVE_STDERR" <<'ROWS'
c typecheck.macro.walk_segment_fallback_flattens = 0
c typecheck.macro.walk_segment_splits >= 5
c typecheck.macro.walk_segment_delta_decls >= 5
ROWS

# Full-mode struct and enum vectors instantiate `(eq.eq S)`, whose generated
# body imports the already-loaded `stdlib.eq`. That import loads no new
# declarations, so it extends the live tables instead of flattening the whole
# program and rebuilding them.
echo "[compile-profile] full-mode struct and enum vectors import loaded stdlib.eq"
run_logged "$VECTOR_STRUCT_STDOUT" "$VECTOR_STRUCT_STDERR" "profiled struct-vector fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/compile_profile_vector_struct_full.tl \
    -o "$VECTOR_STRUCT_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root . --stdlib-root stdlib --opt-level 1
profile_rows "$VECTOR_STRUCT_STDOUT" "$VECTOR_STRUCT_STDERR" <<'ROWS'
c typecheck.macro.walk_segment_fallback_flattens = 0
c typecheck.macro.walk_segment_incremental_imports >= 2
c typecheck.macro.live_rebuilds = 1
ROWS

for counter in \
    checked_program.pre_decls.functions \
    checked_program.reachable.decls \
    checked_program.reachable.functions \
    ir.after_decls.functions \
    ir.after_decls.blocks \
    ir.after_decls.instructions; do
    one_value=$(profile_live_counter_value_in \
        "$VECTOR_ONE_STDERR" \
        "lower.$counter")
    five_value=$(profile_live_counter_value_in \
        "$VECTOR_FIVE_STDERR" \
        "lower.$counter")
    if [ "$one_value" -le 0 ] || [ "$five_value" -le "$one_value" ]; then
        show_failure_logs "$VECTOR_ONE_STDOUT" "$VECTOR_ONE_STDERR"
        show_failure_logs "$VECTOR_FIVE_STDOUT" "$VECTOR_FIVE_STDERR"
        fail "profile counter lower.$counter did not grow from one to five identities: one=$one_value five=$five_value"
    fi
done

echo "[compile-profile] compact vector identity counters generated_decl_checks=$VECTOR_ONE_DECL_CHECKS/$VECTOR_FIVE_DECL_CHECKS"

echo "[compile-profile] check generated import fixture"
run_logged "$GEN_IMPORT_STDOUT" "$GEN_IMPORT_STDERR" "profiled generated import fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_generated_import.tl \
    --stdlib-root . --stdlib-root stdlib
assert_segmented_program_view_in \
    "$GEN_IMPORT_STDERR" \
    "$GEN_IMPORT_STDOUT" \
    "$GEN_IMPORT_STDERR"

# The generated module imports stdlib.string; the single demand-driven pass
# loads and forces that file import inline. Loading new declarations takes the
# file fallback, which rebuilds the live tables and retires the old symbols.
profile_rows "$GEN_IMPORT_STDOUT" "$GEN_IMPORT_STDERR" <<'ROWS'
lacks typecheck.macro.fixed_point_
has compile-profile|typecheck.macro_scratch_release|
c typecheck.macro.walk_segment_fallback_file_flattens >= 1
c typecheck.macro.walk_segment_incremental_imports = 0
c typecheck.macro.retention_retired_symbol_rotations >= 1
c typecheck.macro.retention_retired_symbols_max_bytes >= 1
ROWS

echo "[compile-profile] check additive CTFE splice fixture"
run_logged "$CTFE_SPLICE_STDOUT" "$CTFE_SPLICE_STDERR" "profiled additive CTFE splice fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_ctfe_splice_delta.tl \
    --stdlib-root . --stdlib-root stdlib
assert_segmented_program_view_in \
    "$CTFE_SPLICE_STDERR" \
    "$CTFE_SPLICE_STDOUT" \
    "$CTFE_SPLICE_STDERR"

# Fresh ordinary/module/file nominals remain visible to later reflection. The
# fixture also forces vector growth and one first-wins collision: every clear
# has a measured rebuild, and capacity never makes the cache unavailable.
# Top-env maintenance follows the same additive splice contract.
profile_rows "$CTFE_SPLICE_STDOUT" "$CTFE_SPLICE_STDERR" <<'ROWS'
sum typecheck.macro.walk_splice_ctfe_builds = typecheck.macro.walk_splice_ctfe_rebuilds + 1
sum typecheck.macro.walk_splice_ctfe_rebuilds = typecheck.macro.walk_splice_ctfe_cleared
c typecheck.macro.walk_splice_ctfe_extensions >= 1
c typecheck.macro.walk_splice_ctfe_semantic_rejections >= 1
c typecheck.macro.walk_splice_ctfe_capacity_grows >= 1
c typecheck.macro.walk_splice_ctfe_cache_unavailable = 0
c typecheck.macro.walk_splice_env_reresolve_calls >= 1
c typecheck.macro.walk_splice_env_reresolve_candidates >= 1
c typecheck.macro.walk_splice_env_fallbacks = 0
ROWS

echo "[compile-profile] check generated result import fixture"
run_logged "$RESULT_IMPORT_STDOUT" "$RESULT_IMPORT_STDERR" "profiled generated result import fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_result_import.tl \
    --stdlib-root . --stdlib-root stdlib

profile_rows "$RESULT_IMPORT_STDOUT" "$RESULT_IMPORT_STDERR" <<'ROWS'
has stdlib.result/result arity=2 calls=1
lacks typecheck.macro.fixed_point_
ROWS

echo "[compile-profile] check cross-file single-compilation fixture"
run_logged "$CROSS_SINGLE_STDOUT" "$CROSS_SINGLE_STDERR" "profiled cross-file single-compilation fixture check failed" \
    "$PROFILE_BIN" check \
    tests/integration/compile_profile_cross_file_single_compilation.tl --stdlib-root . \
    --stdlib-root stdlib

# Three modules import the same (vector i64) instantiation: the program-global
# memo materializes it once, so the two later importers are memo hits. Vector
# contains uses the shared generated equality module, so exactly two identities
# are materialized. The vector catalog is materialized in full, so the
# partial-catalog shadow-validation counter stays zero.
profile_rows "$CROSS_SINGLE_STDOUT" "$CROSS_SINGLE_STDERR" <<'ROWS'
c typecheck.macro.generated_module_memo_hits = 2
c typecheck.macro.generated_module_materializations = 2
c typecheck.macro.generated_module_catalog_builds = 2
c typecheck.macro.generated_module_catalog_hits = 2
c typecheck.macro.generated_module_catalog_validations = 0
ROWS
CROSS_SINGLE_DECL_CHECKS=$(profile_counter_value_in \
    "$CROSS_SINGLE_STDERR" \
    "typecheck.macro.generated_decl_checks")
if [ "$CROSS_SINGLE_DECL_CHECKS" -le 0 ]; then
    show_failure_logs "$CROSS_SINGLE_STDOUT" "$CROSS_SINGLE_STDERR"
    fail "repeated generated identity emitted no generated declaration checks"
fi

echo "[compile-profile] check inert generated import fixture"
run_logged "$GEN_IMPORT_INERT_STDOUT" "$GEN_IMPORT_INERT_STDERR" "profiled inert generated import fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_generated_import_inert.tl \
    --stdlib-root . --stdlib-root stdlib

# The generated module imports a source file by path; the single
# demand-driven pass loads it inline.
profile_rows "$GEN_IMPORT_INERT_STDOUT" "$GEN_IMPORT_INERT_STDERR" <<'ROWS'
lacks typecheck.macro.fixed_point_
ROWS

echo "[compile-profile] check generated module replay lazy fixture"
run_logged "$REPLAY_STDOUT" "$REPLAY_STDERR" "profiled generated replay fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_generated_replay_lazy.tl \
    --stdlib-root . --stdlib-root stdlib

profile_rows "$REPLAY_STDOUT" "$REPLAY_STDERR" <<'ROWS'
has compile-profile-detail|typecheck.macro_expand|
# A memoized module is never re-expanded: the repeated import is a memo hit of
# the single demand-driven walk.
has compile-profile|typecheck.macro.generated_module_memo_hits|
lacks typecheck.macro.fixed_point_
c typecheck.macro.generated_module_memo_hits >= 1
# Local generated-import worklist processing and generated-identity shortcuts can
# reduce these detail rows; keep upper bounds to guard against re-expanding the
# repeated replay import.
lines<= 2 profile-replay-user arity=1 calls=1
lines<= 2 profile-replay-nested arity=2 calls=1
# The repeated profile-replay-user import is structurally identical. It must not
# add another whole-program macro setup/walk pass just to discover no new work.
# Keep this as an upper bound so future local-worklist fixes can reduce it.
lines<= 7 compile-profile|typecheck.macro_setup|
lines<= 7 compile-profile|typecheck.macro_walk|
ROWS

echo "[compile-profile] check layout/spec counter fixture"
run_logged "$LAYOUT_STDOUT" "$LAYOUT_STDERR" "profiled layout/spec fixture check failed" \
    "$PROFILE_BIN" check tests/integration/compile_profile_layout_spec.tl \
    --stdlib-root . --stdlib-root stdlib

profile_rows "$LAYOUT_STDOUT" "$LAYOUT_STDERR" <<'ROWS'
has compile-profile|typecheck.layout.repr_c_field_builds|
has compile-profile|typecheck.layout.repr_c_field_visits|
has compile-profile|typecheck.layout.inline_field_builds|
has compile-profile|typecheck.layout.inline_field_visits|
has compile-profile|typecheck.layout.inline_payload_builds|
has compile-profile|typecheck.layout.inline_payload_visits|
has compile-profile|typecheck.layout.inline_variant_builds|
has compile-profile|typecheck.layout.inline_variant_visits|
has compile-profile|typecheck.layout.stdlib_field_spec_builds|
has compile-profile|typecheck.layout.stdlib_field_spec_visits|
has compile-profile|typecheck.layout.stdlib_variant_spec_builds|
has compile-profile|typecheck.layout.stdlib_variant_spec_visits|
has compile-profile|typecheck.layout.cache_hits|
has compile-profile|typecheck.layout.cache_misses|
has compile-profile|typecheck.layout.cache_bypasses|
ROWS

echo "[compile-profile] compile optimizer escape fixture"
run_logged "$OPT_STDOUT" "$OPT_STDERR" "profiled optimized fixture compile failed" \
    "$PROFILE_BIN" compile tests/integration/compile_profile_optimizer_escape.tl \
    -o "$OPT_ASM" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) \
    --stdlib-root . --stdlib-root stdlib --opt-level 1

profile_rows "$OPT_STDOUT" "$OPT_STDERR" <<'ROWS'
has compile-profile|optimize.functions|
has compile-profile|optimize.load_cse.max_table_size|
has compile-profile|optimize.load_cse.max_kinds_size|
has compile-profile|optimize.load_cse.table_cap_hits|
has compile-profile|optimize.load_cse.kinds_cap_hits|
has compile-profile|optimize.load_cse.field_key_drops|
has compile-profile-detail|optimize.escape.body|
has compile-profile-detail|optimize.escape.dce_escape|
has compile-profile-detail|optimize.escape.restore|
has |1|main
has compile-profile|lower.ast_expr_pool.macro_expand.len|
has compile-profile|lower.ast_expr_pool.macro_expand.capacity|
has compile-profile|lower.ast_type_pool.macro_expand.len|
has compile-profile|lower.ast_type_pool.macro_expand.capacity|
has compile-profile|lower.ast_expr_pool.typecheck.len|
has compile-profile|lower.ast_expr_pool.typecheck.capacity|
has compile-profile|lower.ast_type_pool.typecheck.len|
has compile-profile|lower.ast_type_pool.typecheck.capacity|
has compile-profile|lower.ast_expr_pool.pre_decls.len|
has compile-profile|lower.ast_expr_pool.pre_decls.capacity|
has compile-profile|lower.ast_type_pool.pre_decls.len|
has compile-profile|lower.ast_type_pool.pre_decls.capacity|
has compile-profile|lower.checked_program.pre_decls.decls|
has compile-profile|lower.checked_program.pre_decls.functions|
has compile-profile|lower.checked_program.reachable.decls|
has compile-profile|lower.checked_program.reachable.functions|
has compile-profile|lower.ir.after_decls.functions|
has compile-profile|lower.ir.after_decls.blocks|
has compile-profile|lower.ir.after_decls.instructions|
has compile-profile|lower.ir_arena.after_decls.active|
has compile-profile|lower.name_env.binds|
has compile-profile|lower.name_env.lookups|
has compile-profile|lower.name_env.lookup_steps|
has compile-profile|lower.name_env.stores|
has compile-profile|lower.name_env.store_grows|
has compile-profile|lower.name_env.materializations|
has compile-profile|lower.name_env.materialized_entries|
has compile-profile|lower.name_cache.builds|
has compile-profile|lower.name_cache.entries|
has compile-profile|lower.name_cache.lookups|
has compile-profile|lower.name_cache.local_hits|
has compile-profile|lower.name_cache.local_misses|
has compile-profile|lower.module_name_cache.lookups|
has compile-profile|lower.module_name_cache.hits|
has compile-profile|lower.module_name_cache.entries|
has compile-profile|lower.module_local_view.lookups|
has compile-profile|lower.module_local_view.hits|
has compile-profile|lower.module_local_view.entries|
ROWS

    echo "[compile-profile] verify exhaustive stdlib tlci identity differential"
    run_tracked sh scripts/verify-stdlib-tlci-identity-differential.sh "$PROFILE_BIN"
}

# Stage src/ and stdlib/ once so both concurrent surface_fallback cases share
# one readonly tree instead of copying both directories twice.
prepare_surface_shared_tree

# The summary lane owns one full-compile slot through its producer fallback.
# The detail build hands its slot to the Windows selfhost and source fallback
# lane. At most two main.tl compiles run alongside the fixture workers.
( init_worker_traps; run_profile_build ) > "$WORKDIR/lane-profile-build.log" 2>&1 &
_pid_profile_build=$!
( init_worker_traps; run_summary_and_compiler_lane ) > "$WORKDIR/lane-summary.log" 2>&1 &
_pid_summary=$!
ACTIVE_BG_PIDS="$_pid_profile_build $_pid_summary"

_rc_profile_build=0
wait "$_pid_profile_build" || _rc_profile_build=$?
ACTIVE_BG_PIDS="$_pid_summary"
cat "$WORKDIR/lane-profile-build.log" || true
if [ "$_rc_profile_build" -ne 0 ]; then
    cleanup_bg_pids
    fail "profile-enabled CLI build lane failed (status $_rc_profile_build)"
fi

# ci-verify reuses this one profile compiler for the sustained production-route
# gate instead of paying for a second full self-compile. The handoff is written
# only after a successful link and consumed only after this verifier passes.
if [ -n "${TYPELISP_COMPILE_PROFILE_CLI_PATH_FILE:-}" ]; then
    mkdir -p "$(dirname -- "$TYPELISP_COMPILE_PROFILE_CLI_PATH_FILE")"
    printf '%s\n' "$PROFILE_BIN" > "$TYPELISP_COMPILE_PROFILE_CLI_PATH_FILE"
fi

( init_worker_traps; run_surface_lane ) > "$WORKDIR/lane-surface.log" 2>&1 &
_pid_surface=$!
( init_worker_traps; run_profile_fixtures_a ) > "$WORKDIR/lane-fixtures-a.log" 2>&1 &
_pid_fixtures_a=$!
( init_worker_traps; run_profile_fixtures_b ) > "$WORKDIR/lane-fixtures-b.log" 2>&1 &
_pid_fixtures_b=$!
( init_worker_traps; run_comptime_host_smoke ) > "$WORKDIR/lane-comptime-host.log" 2>&1 &
_pid_comptime_host=$!
ACTIVE_BG_PIDS="$_pid_summary $_pid_surface $_pid_fixtures_a $_pid_fixtures_b $_pid_comptime_host"

_rc_summary=0
_rc_surface=0
_rc_fixtures_a=0
_rc_fixtures_b=0
_rc_comptime_host=0
wait "$_pid_summary" || _rc_summary=$?
wait "$_pid_surface" || _rc_surface=$?
wait "$_pid_fixtures_a" || _rc_fixtures_a=$?
wait "$_pid_fixtures_b" || _rc_fixtures_b=$?
wait "$_pid_comptime_host" || _rc_comptime_host=$?
ACTIVE_BG_PIDS=

cat "$WORKDIR/lane-fixtures-a.log" || true
cat "$WORKDIR/lane-surface.log" || true
cat "$WORKDIR/lane-summary.log" || true
cat "$WORKDIR/lane-fixtures-b.log" || true
cat "$WORKDIR/lane-comptime-host.log" || true

[ "$_rc_fixtures_a" -eq 0 ] || fail "compile-profile fixtures-a lane failed (status $_rc_fixtures_a)"
[ "$_rc_surface" -eq 0 ] || fail "compile-profile surface-fallback lane failed (status $_rc_surface)"
[ "$_rc_summary" -eq 0 ] || fail "compile-profile summary/compiler lane failed (status $_rc_summary)"
[ "$_rc_fixtures_b" -eq 0 ] || fail "compile-profile fixtures-b lane failed (status $_rc_fixtures_b)"
[ "$_rc_comptime_host" -eq 0 ] || fail "compile-profile comptime-host lane failed (status $_rc_comptime_host)"

cmp "$SURFACE_SOURCE_ASM" "$WORKDIR/surface-source-mismatch.s" >/dev/null ||
    fail "source-mismatch fallback differs from explicit source output"
cmp "$SURFACE_SOURCE_ASM" "$WORKDIR/surface-producer-mismatch.s" >/dev/null ||
    fail "producer-mismatch fallback differs from explicit source output"
cmp "$BATCH_ARITH" "$NORMAL_BATCH_ARITH" >/dev/null ||
    fail "profile-enabled batch changed normal arithmetic assembly"
cmp "$BATCH_FUNCTIONS" "$NORMAL_BATCH_FUNCTIONS" >/dev/null ||
    fail "profile-enabled batch changed normal functions assembly"

echo "[compile-profile] ok"
