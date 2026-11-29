#!/usr/bin/env sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-native-link.sh"
. "$ROOT/scripts/lib-correctness-pool.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
native_link_detect_host
configure_toolchain
WORK=${TYPELISP_BACKEND_IMPORT_WORK:-"$ROOT/target/exp/backend-source-import-context"}
mkdir -p "$WORK"
. "$ROOT/scripts/lib-fixture-inventory.sh"
fixture_inventory_load tests/fixtures/backend-source-import.fixtures.cases "$WORK/fixtures.tsv"
TAB=$(printf '\t')
DRIVER="$WORK/oracle$NL_BIN_EXT"

run_expected() {
    _run_name=$1
    _run_binary=$2
    _run_status=0
    "$_run_binary" > "$WORK/$_run_name.stdout" 2> "$WORK/$_run_name.stderr" || _run_status=$?
    if [ "$_run_status" -ne 42 ]; then
        cat "$WORK/$_run_name.stdout" "$WORK/$_run_name.stderr" >&2
        fail "$_run_name returned $_run_status, expected 42"
    fi
    [ ! -s "$WORK/$_run_name.stdout" ] && [ ! -s "$WORK/$_run_name.stderr" ] ||
        fail "$_run_name produced unexpected output"
}

check_assembly() {
    _asm_name=$1
    _asm_source=$2
    "$DRIVER" "$NL_HOST_OS" asm "$_asm_source" "$WORK/$_asm_name.s"
    assemble_and_link "$COMPILER" "$_asm_name" "$WORK/$_asm_name.s" \
        "$WORK/$_asm_name.$NL_OBJ_EXT" "$WORK/$_asm_name$NL_BIN_EXT"
    run_expected "$_asm_name" "$WORK/$_asm_name$NL_BIN_EXT"
}

check_cli() {
    _cli_name=$1
    _cli_source=$2
    "$COMPILER" build "$_cli_source" --target "$NL_BOOTSTRAP_TARGET" \
        --stdlib-root stdlib --stdlib-root src --opt-level 0 -o "$WORK/$_cli_name$NL_BIN_EXT"
    run_expected "$_cli_name" "$WORK/$_cli_name$NL_BIN_EXT"
}

check_object() {
    "$DRIVER" "$NL_HOST_OS" object "$2" "$WORK/$1.$NL_OBJ_EXT"
    link_native_object "$1" "$WORK/$1.$NL_OBJ_EXT" "$WORK/$1$NL_BIN_EXT"
    run_expected "$1" "$WORK/$1$NL_BIN_EXT"
}

check_admission() {
    status=0
    "$DRIVER" "$NL_HOST_OS" admission "$2" "$WORK/unused" \
        > "$WORK/$1.stdout" 2> "$WORK/$1.stderr" || status=$?
    [ "$status" -eq 2 ] || fail "allocation object was not explicitly excluded: $status"
    printf 'unsupported-object-semantics\n' > "$WORK/$1.expected"
    cmp "$WORK/$1.expected" "$WORK/$1.stdout"
    [ ! -s "$WORK/$1.stderr" ] || fail "allocation exclusion produced unexpected stderr"
}

correctness_pool_job() {
    case "$1" in
        oracle)
            "$COMPILER" build tools/backend-source-import-oracle/main.tl \
                --stdlib-root stdlib --stdlib-root src --opt-level 2 -o "$DRIVER"
            return
            ;;
        *-cli) ;;
        *)
            # The dependency guarantees the recorded status is ready. Replay
            # reports an oracle failure first, and no route uses a stale oracle.
            read -r oracle_status < "$CORRECTNESS_POOL_DIR/oracle.status"
            [ "$oracle_status" -eq 0 ] || return 0
            ;;
    esac
    fixture=${1%-*}
    case "$fixture" in
        str-cat) source=tests/fixtures/backend_source_import_str_cat.tl ;;
        *) source=$(awk -F "$TAB" -v fixture="$fixture" '$1 == fixture { print $2 }' "$WORK/fixtures.tsv") ;;
    esac
    case "$1" in
        *-asm) check_assembly "$1" "$source" ;;
        *-object) check_object "$1" "$source" ;;
        *-cli) check_cli "$1" "$source" ;;
        str-cat-admission) check_admission "$1" "$source" ;;
        *) fail "unknown backend source import job: $1" ;;
    esac
}

# Queue order is also replay order. Reserve three slots for the large oracle
# build so CLI routes can run beside it with limited contention. Once it
# finishes, all four slots are available for the remaining route checks.
queue="$WORK/correctness.queue"
{
    printf 'oracle|3\n'
    while IFS=$TAB read -r fixture primary; do
        fixture_inventory_require "$WORK/fixtures.tsv" "$primary"
        printf '%s-asm|1|oracle\n%s-object|1|oracle\n%s-cli|1\n' "$fixture" "$fixture" "$fixture"
    done < "$WORK/fixtures.tsv"
    # Raw source-helper images do not certify complete runtime bodies (#8317).
    printf '%s\n' 'str-cat-asm|1|oracle' 'str-cat-cli|1' 'str-cat-admission|1|oracle'
} > "$queue"

correctness_pool_run "$WORK" 4 < "$queue"
checks=$(awk 'END { print NR - 1 }' "$queue")
[ "$checks" -eq 12 ] || fail "expected all 12 route checks, got $checks"
printf 'Backend source imports: %s route checks passed on %s\n' "$checks" "$NL_HOST_OS"
