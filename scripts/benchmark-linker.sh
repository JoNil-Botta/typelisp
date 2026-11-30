#!/usr/bin/env sh
set -eu

# benchmark-linker.sh - Linux x86-64 static ELF linker benchmark suite
# (wild/mold methodology).
#
# Compares TypeLisp's internal static ELF linker (typelisp-static-elf-v1 via
# tools/linker-bench/driver.tl) against installed host ELF linkers (ld.bfd,
# ld.lld [1t & mt], ld.gold [1t & mt]) on deterministic synthetic ELF64
# workloads (tools/linker-bench/gen.tl) and real hydrated stage0 compiler
# objects (+ libstdlib.a).

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-benchmark-cycles.sh"

usage() {
    cat <<'EOF'
usage: scripts/benchmark-linker.sh [options] [typelisp-compiler]

Options:
  --workloads LIST         Comma-separated workloads:
                             synth_smoke, synth_release_medium,
                             synth_release_large, synth_debug_large,
                             stage0_opt1_hydrated, stage0_opt2_hydrated,
                             stage0_debug_hydrated
                           Aliases: all (default: all except synth_smoke),
                           synth (medium, large, debug), real (stage0_*).
  --linkers LIST           Comma-separated linkers (default: auto-detect all
                           installed: typelisp-static-elf-v1,ld.bfd,
                           ld.lld-1t,ld.lld-mt,ld.gold-1t,ld.gold-mt)
  --out DIR                Output directory (default: target/exp/linker-bench)
  --warmup N               Interleaved warmup rounds per leg (default: 2)
  --runs N                 Interleaved timed runs per leg (default: 7)
  --cache-mode MODE        warm (default) or cold-drop (fails closed without
                           /proc/sys/vm/drop_caches permission)
  --allow-tmpfs            Permit --out on tmpfs/ramfs (refused by default)
  --no-remove-output       Skip removing host-linker outputs before runs
                           (default: remove output before every timed run;
                           typelisp-static-elf-v1 always uses a fresh path)
  --perf                   Require separate 6-counter un-multiplexed perf stat
  --no-perf                Skip perf stat counter pass
  --perf-runs N            Runs per perf counter group (default: 3)
  --phase-profile          Collect typelisp-static-elf-v1 --phase-profile TSV
  --build-id-sensitivity   Measure host build-id style sensitivity (none/sha1/fast/sha256)
  --threads N              Explicit thread count for ld.lld-mt / ld.gold-mt
  --self-test              Run fast self-test (no PMU or ld.lld/ld.gold needed)
  -h, --help               Show this help

Environment:
  TYPELISP_BIN             Default TypeLisp compiler (default: target/stage0/typelisp)
  LINKER_BENCH_TIME_BIN    GNU time binary (default: /usr/bin/time, ~/.local/bin/time)
EOF
}

fail() {
    echo "[benchmark-linker] ERROR: $*" >&2
    exit 1
}

fail_usage() {
    echo "[benchmark-linker] ERROR: $*" >&2
    exit 2
}

bench_safe_name() {
    printf '%s' "$1" | tr '/: ' '___' | tr -cd 'A-Za-z0-9_.-'
}

bench_show_logs() {
    for _bsl_f in "$@"; do
        if [ -s "$_bsl_f" ]; then
            echo "--- $_bsl_f ---" >&2
            sed 's/^/  /' "$_bsl_f" >&2
        fi
    done
}

# Defaults
WORKLOADS_ARG=all
LINKERS_ARG=
OUT_DIR="$ROOT/target/exp/linker-bench"
WARMUP=2
RUNS=7
CACHE_MODE=warm
ALLOW_TMPFS=0
REMOVE_OUTPUT=1
PERF_MODE=auto
PERF_RUNS=3
PHASE_PROFILE=0
BUILD_ID_SENSITIVITY=0
THREADS=
SELF_TEST=0
COMPILER_ARG=

while [ "$#" -gt 0 ]; do
    case "$1" in
        --workloads)
            [ "$#" -ge 2 ] || fail_usage "missing value for --workloads"
            WORKLOADS_ARG=$2
            shift 2
            ;;
        --linkers)
            [ "$#" -ge 2 ] || fail_usage "missing value for --linkers"
            LINKERS_ARG=$2
            shift 2
            ;;
        --out)
            [ "$#" -ge 2 ] || fail_usage "missing value for --out"
            OUT_DIR=$2
            shift 2
            ;;
        --warmup)
            [ "$#" -ge 2 ] || fail_usage "missing value for --warmup"
            WARMUP=$2
            shift 2
            ;;
        --runs)
            [ "$#" -ge 2 ] || fail_usage "missing value for --runs"
            RUNS=$2
            shift 2
            ;;
        --cache-mode)
            [ "$#" -ge 2 ] || fail_usage "missing value for --cache-mode"
            CACHE_MODE=$2
            shift 2
            ;;
        --allow-tmpfs)
            ALLOW_TMPFS=1
            shift
            ;;
        --no-remove-output)
            REMOVE_OUTPUT=0
            shift
            ;;
        --perf)
            PERF_MODE=require
            shift
            ;;
        --no-perf)
            PERF_MODE=off
            shift
            ;;
        --perf-runs)
            [ "$#" -ge 2 ] || fail_usage "missing value for --perf-runs"
            PERF_RUNS=$2
            shift 2
            ;;
        --phase-profile)
            PHASE_PROFILE=1
            shift
            ;;
        --build-id-sensitivity)
            BUILD_ID_SENSITIVITY=1
            shift
            ;;
        --threads)
            [ "$#" -ge 2 ] || fail_usage "missing value for --threads"
            THREADS=$2
            shift 2
            ;;
        --self-test)
            SELF_TEST=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*)
            fail_usage "unknown option: $1"
            ;;
        *)
            [ -z "$COMPILER_ARG" ] || fail_usage "unexpected argument: $1"
            COMPILER_ARG=$1
            shift
            ;;
    esac
done

case "$(uname -s)" in
    Linux*) ;;
    *) fail "benchmark-linker.sh requires Linux x86-64 (got $(uname -s))" ;;
esac

case "$(uname -m)" in
    x86_64 | amd64) ;;
    *) fail "benchmark-linker.sh requires x86-64 host (got $(uname -m))" ;;
esac

validate_nonneg_int() {
    case "$2" in
        '' | *[!0-9]*) fail_usage "$1 requires a non-negative integer (got $2)" ;;
    esac
}

validate_pos_int() {
    case "$2" in
        '' | *[!0-9]* | 0) fail_usage "$1 requires a positive integer (got $2)" ;;
    esac
}

validate_nonneg_int --warmup "$WARMUP"
validate_pos_int --runs "$RUNS"
validate_pos_int --perf-runs "$PERF_RUNS"
if [ -n "$THREADS" ]; then
    validate_pos_int --threads "$THREADS"
fi

case "$CACHE_MODE" in
    warm | cold-drop) ;;
    *) fail_usage "--cache-mode must be warm or cold-drop (got $CACHE_MODE)" ;;
esac

resolve_compiler() {
    _rc_bin=${COMPILER_ARG:-${TYPELISP_BIN:-target/stage0/typelisp}}
    case "$_rc_bin" in
        */*) ;;
        *) _rc_bin=$(command -v "$_rc_bin" 2>/dev/null || printf '%s' "$_rc_bin") ;;
    esac
    case "$_rc_bin" in
        /*) ;;
        *) _rc_bin="$ROOT/$_rc_bin" ;;
    esac
    [ -x "$_rc_bin" ] || fail "TypeLisp compiler not executable: $_rc_bin (run scripts/fetch-stage0.sh or pass compiler path)"
    COMPILER=$_rc_bin
}

resolve_time_bin() {
    TIME_BIN=${LINKER_BENCH_TIME_BIN:-}
    if [ -z "$TIME_BIN" ]; then
        for _rtb_c in /usr/bin/time "$HOME/.local/bin/time"; do
            if [ -x "$_rtb_c" ]; then
                TIME_BIN=$_rtb_c
                break
            fi
        done
    fi
    [ -n "$TIME_BIN" ] && [ -x "$TIME_BIN" ] ||
        fail "GNU time is required (/usr/bin/time or ~/.local/bin/time, or set LINKER_BENCH_TIME_BIN)"
    _rtb_probe=$("$TIME_BIN" -f '%M' true 2>&1 >/dev/null || true)
    case "$_rtb_probe" in
        '' | *[!0-9]*)
            fail "$TIME_BIN does not appear to be GNU time (-f '%M' returned '$_rtb_probe')"
            ;;
    esac
}

# Check filesystem type of a path (walking up to nearest existing ancestor)
# WITHOUT creating any directory. Refuses tmpfs/ramfs unless --allow-tmpfs.
fs_type_of_path() {
    _ftop_p=$1
    case "$_ftop_p" in
        /*) ;;
        *) _ftop_p="$ROOT/$_ftop_p" ;;
    esac
    while [ ! -e "$_ftop_p" ]; do
        _ftop_parent=$(dirname -- "$_ftop_p")
        if [ "$_ftop_parent" = "$_ftop_p" ]; then
            break
        fi
        _ftop_p=$_ftop_parent
    done
    stat -f -c '%T' "$_ftop_p" 2>/dev/null | tr '[:upper:]' '[:lower:]' || printf 'unknown\n'
}

guard_output_filesystem() {
    _gof_dir=$1
    _gof_allow=$2
    OUT_FS_TYPE=$(fs_type_of_path "$_gof_dir")
    case "$OUT_FS_TYPE" in
        tmpfs | ramfs)
            if [ "$_gof_allow" -ne 1 ]; then
                echo "[benchmark-linker] ERROR: refusing to benchmark on $OUT_FS_TYPE ($1); tmpfs/ramfs distorts page-cache and writeback costs. Use a disk-backed --out path or pass --allow-tmpfs to override." >&2
                return 2
            fi
            ;;
    esac
    return 0
}

now_ns() {
    _nn_val=$(date +%s%N 2>/dev/null || true)
    case "$_nn_val" in
        '' | *[!0-9]*)
            _nn_ms=$(date +%s%3N 2>/dev/null || true)
            case "$_nn_ms" in
                '' | *[!0-9]*) printf '%s000000000\n' "$(date +%s)" ;;
                *) printf '%s000000\n' "$_nn_ms" ;;
            esac
            ;;
        *) printf '%s\n' "$_nn_val" ;;
    esac
}

drop_caches_once() {
    sync
    if [ -w /proc/sys/vm/drop_caches ]; then
        (printf '3\n' > /proc/sys/vm/drop_caches) 2>/dev/null && return 0
        return 1
    fi
    if command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; then
        sudo -n sh -c 'sync && printf "3\n" > /proc/sys/vm/drop_caches'
        return $?
    fi
    return 1
}

verify_cache_mode() {
    if [ "$CACHE_MODE" = cold-drop ]; then
        drop_caches_once ||
            fail "--cache-mode cold-drop requires write permission to /proc/sys/vm/drop_caches (or passwordless sudo); refusing to fall back to warm cache"
    fi
}

detect_host_linkers() {
    LD_BFD_BIN=$(command -v ld.bfd 2>/dev/null || command -v ld 2>/dev/null || true)
    LD_LLD_BIN=$(command -v ld.lld 2>/dev/null || true)
    LD_GOLD_BIN=$(command -v ld.gold 2>/dev/null || true)
    DETECTED_LINKERS="typelisp-static-elf-v1"
    if [ -n "$LD_BFD_BIN" ]; then
        DETECTED_LINKERS="$DETECTED_LINKERS,ld.bfd"
    fi
    if [ -n "$LD_LLD_BIN" ]; then
        DETECTED_LINKERS="$DETECTED_LINKERS,ld.lld-1t,ld.lld-mt"
    fi
    if [ -n "$LD_GOLD_BIN" ]; then
        DETECTED_LINKERS="$DETECTED_LINKERS,ld.gold-1t,ld.gold-mt"
    fi
    if [ -z "$LINKERS_ARG" ]; then
        ACTIVE_LINKERS=$DETECTED_LINKERS
    else
        ACTIVE_LINKERS=
        _dhl_rem=$LINKERS_ARG
        while [ -n "$_dhl_rem" ]; do
            case "$_dhl_rem" in
                *,*) _dhl_l=${_dhl_rem%%,*}; _dhl_rem=${_dhl_rem#*,} ;;
                *) _dhl_l=$_dhl_rem; _dhl_rem= ;;
            esac
            [ -n "$_dhl_l" ] || continue
            case "$_dhl_l" in
                typelisp-static-elf-v1) ;;
                ld.bfd) [ -n "$LD_BFD_BIN" ] || fail "requested linker ld.bfd is not installed" ;;
                ld.lld-1t | ld.lld-mt) [ -n "$LD_LLD_BIN" ] || fail "requested linker $_dhl_l is not installed" ;;
                ld.gold-1t | ld.gold-mt) [ -n "$LD_GOLD_BIN" ] || fail "requested linker $_dhl_l is not installed" ;;
                *) fail_usage "unknown linker: $_dhl_l" ;;
            esac
            ACTIVE_LINKERS="${ACTIVE_LINKERS:+$ACTIVE_LINKERS,}$_dhl_l"
        done
        [ -n "$ACTIVE_LINKERS" ] || fail_usage "--linkers produced empty linker list"
    fi
}

expand_workloads() {
    ACTIVE_WORKLOADS=
    _ew_rem=$1
    while [ -n "$_ew_rem" ]; do
        case "$_ew_rem" in
            *,*) _ew_w=${_ew_rem%%,*}; _ew_rem=${_ew_rem#*,} ;;
            *) _ew_w=$_ew_rem; _ew_rem= ;;
        esac
        [ -n "$_ew_w" ] || continue
        case "$_ew_w" in
            all)
                _ew_add="synth_release_medium,synth_release_large,synth_debug_large,stage0_opt1_hydrated,stage0_opt2_hydrated,stage0_debug_hydrated"
                ;;
            synth)
                _ew_add="synth_release_medium,synth_release_large,synth_debug_large"
                ;;
            real)
                _ew_add="stage0_opt1_hydrated,stage0_opt2_hydrated,stage0_debug_hydrated"
                ;;
            synth_smoke | synth_release_medium | synth_release_large | synth_debug_large | stage0_opt1_hydrated | stage0_opt2_hydrated | stage0_debug_hydrated)
                _ew_add=$_ew_w
                ;;
            *)
                fail_usage "unknown workload: $_ew_w"
                ;;
        esac
        ACTIVE_WORKLOADS="${ACTIVE_WORKLOADS:+$ACTIVE_WORKLOADS,}$_ew_add"
    done
    [ -n "$ACTIVE_WORKLOADS" ] || fail_usage "--workloads produced empty list"
}

build_bench_tools() {
    _bbt_dir=$1
    mkdir -p "$_bbt_dir"
    DRIVER_BIN="$_bbt_dir/driver"
    GEN_BIN="$_bbt_dir/gen"
    echo "[benchmark-linker] building tools/linker-bench/driver.tl (--opt-level 2)"
    "$COMPILER" build "$ROOT/tools/linker-bench/driver.tl" \
        --stdlib-root "$ROOT/src" --stdlib-root "$ROOT/stdlib" \
        --opt-level 2 -o "$DRIVER_BIN" >"$_bbt_dir/driver.build.log" 2>&1 || {
        cat "$_bbt_dir/driver.build.log" >&2
        fail "failed to build tools/linker-bench/driver.tl"
    }
    echo "[benchmark-linker] building tools/linker-bench/gen.tl (--opt-level 2)"
    "$COMPILER" build "$ROOT/tools/linker-bench/gen.tl" \
        --stdlib-root "$ROOT/stdlib" \
        --opt-level 2 -o "$GEN_BIN" >"$_bbt_dir/gen.build.log" 2>&1 || {
        cat "$_bbt_dir/gen.build.log" >&2
        fail "failed to build tools/linker-bench/gen.tl"
    }
}

# Build argv for a linker invocation and run a caller-supplied wrapper command
# prefixed before the linker command (or direct execution when wrapper is empty).
# Usage: run_linker_cmd <linker> <variant> <build_id_style> <rsp> <out_bin> <mode> [wrapper_args...]
# Modes:
#   direct       -> runs linker directly
#   time FILE    -> runs under $TIME_BIN -f '%U\t%S\t%M\t%e' -o FILE
#   perf FILE EV -> runs under bench_cycles_stat FILE EV
#   phase        -> runs typelisp-static-elf-v1 with --phase-profile
invoke_linker() {
    _il_linker=$1
    _il_variant=$2
    _il_bid=$3
    _il_rsp=$4
    _il_out=$5
    _il_mode=$6
    shift 6

    _il_strip=
    if [ "$_il_variant" = strip-debug ]; then
        _il_strip=-S
    fi
    _il_bid_arg=
    if [ -n "$_il_bid" ]; then
        _il_bid_arg="--build-id=$_il_bid"
    fi

    # Construct linker argv in positional params after saving wrapper args
    _il_w1=${1:-}
    _il_w2=${2:-}
    case "$_il_linker" in
        typelisp-static-elf-v1)
            set -- "$DRIVER_BIN" -static -e _tl_start --gc-sections -z start-stop-gc
            if [ "$_il_mode" = phase ]; then
                set -- "$@" --phase-profile
            fi
            if [ -n "$_il_strip" ]; then
                set -- "$@" "$_il_strip"
            fi
            set -- "$@" "@$_il_rsp" -o "$_il_out"
            ;;
        ld.bfd)
            set -- "$LD_BFD_BIN" -static -e _tl_start -z noexecstack --gc-sections -z start-stop-gc
            [ -z "$_il_strip" ] || set -- "$@" "$_il_strip"
            [ -z "$_il_bid_arg" ] || set -- "$@" "$_il_bid_arg"
            set -- "$@" "@$_il_rsp" -o "$_il_out"
            ;;
        ld.lld-1t)
            set -- "$LD_LLD_BIN" --threads=1 -static -e _tl_start -z noexecstack --gc-sections -z start-stop-gc
            [ -z "$_il_strip" ] || set -- "$@" "$_il_strip"
            [ -z "$_il_bid_arg" ] || set -- "$@" "$_il_bid_arg"
            set -- "$@" "@$_il_rsp" -o "$_il_out"
            ;;
        ld.lld-mt)
            set -- "$LD_LLD_BIN"
            [ -z "$THREADS" ] || set -- "$@" "--threads=$THREADS"
            set -- "$@" -static -e _tl_start -z noexecstack --gc-sections -z start-stop-gc
            [ -z "$_il_strip" ] || set -- "$@" "$_il_strip"
            [ -z "$_il_bid_arg" ] || set -- "$@" "$_il_bid_arg"
            set -- "$@" "@$_il_rsp" -o "$_il_out"
            ;;
        ld.gold-1t)
            set -- "$LD_GOLD_BIN" --no-threads -static -e _tl_start -z noexecstack --gc-sections
            [ -z "$_il_strip" ] || set -- "$@" "$_il_strip"
            [ -z "$_il_bid_arg" ] || set -- "$@" "$_il_bid_arg"
            set -- "$@" "@$_il_rsp" -o "$_il_out"
            ;;
        ld.gold-mt)
            set -- "$LD_GOLD_BIN" --threads
            [ -z "$THREADS" ] || set -- "$@" --thread-count "$THREADS"
            set -- "$@" -static -e _tl_start -z noexecstack --gc-sections
            [ -z "$_il_strip" ] || set -- "$@" "$_il_strip"
            [ -z "$_il_bid_arg" ] || set -- "$@" "$_il_bid_arg"
            set -- "$@" "@$_il_rsp" -o "$_il_out"
            ;;
        *)
            fail "internal error: unknown linker $_il_linker"
            ;;
    esac

    case "$_il_mode" in
        direct | phase)
            "$@"
            ;;
        time)
            "$TIME_BIN" -f '%U	%S	%M	%e' -o "$_il_w1" "$@"
            ;;
        perf)
            bench_cycles_stat "$_il_w1" "$_il_w2" "$@"
            ;;
        *)
            fail "internal error: unknown invoke mode $_il_mode"
            ;;
    esac
}

linker_supports_build_id() {
    _lsb_linker=$1
    _lsb_style=$2
    case "$_lsb_linker:$_lsb_style" in
        typelisp-static-elf-v1:sha256) return 0 ;;
        typelisp-static-elf-v1:*) return 1 ;;
        ld.bfd:none | ld.bfd:sha1) return 0 ;;
        ld.lld-1t:none | ld.lld-1t:sha1 | ld.lld-1t:fast) return 0 ;;
        ld.lld-mt:none | ld.lld-mt:sha1 | ld.lld-mt:fast) return 0 ;;
        ld.gold-1t:none | ld.gold-1t:sha1) return 0 ;;
        ld.gold-mt:none | ld.gold-mt:sha1) return 0 ;;
        *) return 1 ;;
    esac
}

# Verify linked binary execution parity (mandatory on every linked binary).
verify_binary_parity() {
    _vbp_bin=$1
    _vbp_kind=$2
    _vbp_exp_out=$3
    _vbp_exp_exit=$4
    _vbp_log=$5
    [ -x "$_vbp_bin" ] || {
        echo "[benchmark-linker] linked output missing or not executable: $_vbp_bin" >&2
        return 1
    }
    _vbp_want_exit=$(tr -d ' \t\r\n' < "$_vbp_exp_exit")
    _vbp_status=0
    if [ "$_vbp_kind" = real ]; then
        "$_vbp_bin" --version </dev/null >"$_vbp_log.stdout" 2>"$_vbp_log.stderr" || _vbp_status=$?
    else
        "$_vbp_bin" </dev/null >"$_vbp_log.stdout" 2>"$_vbp_log.stderr" || _vbp_status=$?
    fi
    if [ "$_vbp_status" -ne "$_vbp_want_exit" ]; then
        echo "[benchmark-linker] parity failure on $_vbp_bin: exit=$_vbp_status expected=$_vbp_want_exit" >&2
        bench_show_logs "$_vbp_log.stdout" "$_vbp_log.stderr"
        return 1
    fi
    if [ -s "$_vbp_log.stderr" ]; then
        echo "[benchmark-linker] parity failure on $_vbp_bin: unexpected stderr" >&2
        bench_show_logs "$_vbp_log.stderr"
        return 1
    fi
    if ! cmp -s "$_vbp_exp_out" "$_vbp_log.stdout"; then
        echo "[benchmark-linker] parity failure on $_vbp_bin: stdout mismatch" >&2
        echo "  expected: $(head -n 1 "$_vbp_exp_out")" >&2
        echo "  actual:   $(head -n 1 "$_vbp_log.stdout")" >&2
        return 1
    fi
    return 0
}

resolve_or_build_sysroot() {
    _rbs_stage=$1
    _rbs_triple="x86_64-unknown-linux-gnu"
    _rbs_cdir=$(dirname -- "$COMPILER")
    for _rbs_root in "${TYPELISP_SYSROOT:-}" "$_rbs_cdir" "$(dirname -- "$_rbs_cdir")" "$_rbs_stage/sysroot"; do
        if [ -n "$_rbs_root" ] &&
           [ -f "$_rbs_root/lib/$_rbs_triple/stdlib.tli" ] &&
           [ -f "$_rbs_root/lib/$_rbs_triple/libstdlib.a" ]; then
            SYSROOT_DIR=$_rbs_root
            STDLIB_ARCHIVE="$_rbs_root/lib/$_rbs_triple/libstdlib.a"
            return 0
        fi
    done
    SYSROOT_DIR="$_rbs_stage/sysroot"
    echo "[benchmark-linker] building prebuilt stdlib sysroot at $SYSROOT_DIR"
    "$ROOT/scripts/build-stdlib-sysroot.sh" "$COMPILER" "$SYSROOT_DIR" --target linux-x86_64 --jobs 1 \
        >"$_rbs_stage/sysroot.build.log" 2>&1 || {
        cat "$_rbs_stage/sysroot.build.log" >&2
        fail "failed to build prebuilt stdlib sysroot"
    }
    STDLIB_ARCHIVE="$SYSROOT_DIR/lib/$_rbs_triple/libstdlib.a"
    [ -f "$STDLIB_ARCHIVE" ] || fail "missing staged libstdlib.a: $STDLIB_ARCHIVE"
}

inspect_real_object_stats() {
    _iros_name=$1
    _iros_obj=$2
    _iros_ar=$3
    _iros_out=$4
    _iros_obj_bytes=$(stat -c '%s' "$_iros_obj")
    _iros_ar_bytes=0
    _iros_ar_count=0
    _iros_ar_mems=0
    if [ -n "$_iros_ar" ] && [ -f "$_iros_ar" ]; then
        _iros_ar_bytes=$(stat -c '%s' "$_iros_ar")
        _iros_ar_count=1
        _iros_ar_mems=$(ar t "$_iros_ar" | wc -l | tr -d ' ')
    fi
    _iros_total=$((_iros_obj_bytes + _iros_ar_bytes))
    _iros_dwarf=0
    _iros_syms=0
    _iros_relocs=0
    _iros_drelocs=0
    if command -v readelf >/dev/null 2>&1; then
        _iros_dwarf=$(readelf -SW "$_iros_obj" 2>/dev/null | LC_ALL=C awk '
            function hex2dec(h,    i, c, v, n) {
                h = tolower(h); n = length(h); v = 0
                for (i = 1; i <= n; i++) {
                    c = index("0123456789abcdef", substr(h, i, 1)) - 1
                    if (c < 0) return 0
                    v = v * 16 + c
                }
                return v
            }
            /\.debug_|\.rela\.debug_/ {
                for (i = 1; i <= NF; i++) {
                    if ($i == "PROGBITS" || $i == "RELA") {
                        sz = $(i + 3)
                        if (sz ~ /^[0-9a-fA-F]+$/) sum += hex2dec(sz)
                        break
                    }
                }
            }
            END { printf "%.0f\n", sum + 0 }
        ' 2>/dev/null || echo 0)
        case "$_iros_dwarf" in
            '' | *[!0-9]*) _iros_dwarf=0 ;;
        esac
        _iros_syms=$(readelf -sW "$_iros_obj" 2>/dev/null | awk '/^[[:space:]]*[0-9]+:/ {c++} END {print c+0}')
        _iros_reloc_pair=$(readelf -rW "$_iros_obj" 2>/dev/null | LC_ALL=C awk '
            /^Relocation section / {
                in_debug = ($0 ~ /\.rela?\.debug_/) ? 1 : 0
                next
            }
            /^[0-9a-fA-F]{16}[[:space:]]/ {
                total++
                if (in_debug) dbg++
            }
            END { printf "%d\t%d\n", total + 0, dbg + 0 }
        ' 2>/dev/null || printf '0\t0\n')
        _iros_relocs=$(printf '%s\n' "$_iros_reloc_pair" | cut -f1)
        _iros_drelocs=$(printf '%s\n' "$_iros_reloc_pair" | cut -f2)
        case "$_iros_relocs" in '' | *[!0-9]*) _iros_relocs=0 ;; esac
        case "$_iros_drelocs" in '' | *[!0-9]*) _iros_drelocs=0 ;; esac
    fi
    _iros_dpct=$(LC_ALL=C awk -v d="$_iros_dwarf" -v t="$_iros_total" 'BEGIN { printf "%.1f", (t > 0 ? 100.0 * d / t : 0.0) }')
    printf '%s\t1\t%s\t%s\tn/a\t%s\t%s\t%s\t%s\t%s\t%s\tn/a\tn/a\tn/a\n' \
        "$_iros_name" "$_iros_ar_count" "$_iros_ar_mems" "$_iros_total" "$_iros_dwarf" "$_iros_dpct" \
        "$_iros_syms" "$_iros_relocs" "$_iros_drelocs" > "$_iros_out"
}

stage_workload() {
    _sw_name=$1
    _sw_dir="$STAGE_DIR/$_sw_name"
    mkdir -p "$_sw_dir"
    case "$_sw_name" in
        synth_smoke | synth_release_medium | synth_release_large | synth_debug_large)
            _sw_prof=${_sw_name#synth_}
            echo "[benchmark-linker] generating $_sw_name (profile=$_sw_prof)"
            "$GEN_BIN" "$_sw_prof" "$_sw_dir"
            awk -F '\t' -v w="$_sw_name" 'BEGIN { OFS = "\t" } NR == 2 { $1 = w; print }' \
                "$_sw_dir/workload-stats.tsv" >> "$WORKLOADS_TSV"
            printf 'synth\n' > "$_sw_dir/kind"
            ;;
        stage0_opt1_hydrated | stage0_opt2_hydrated | stage0_debug_hydrated)
            resolve_or_build_sysroot "$STAGE_DIR"
            _sw_src_root="$ROOT/src"
            _sw_entry="$_sw_src_root/main.tl"
            case "$_sw_name" in
                stage0_opt1_hydrated) _sw_flags="--opt-level 1" ;;
                stage0_opt2_hydrated) _sw_flags="--opt-level 2" ;;
                stage0_debug_hydrated) _sw_flags="--opt-level 1 --debug" ;;
            esac
            echo "[benchmark-linker] staging $_sw_name ($_sw_flags, hydrated sysroot)"
            # shellcheck disable=SC2086
            TYPELISP_SYSROOT="$SYSROOT_DIR" "$COMPILER" compile "$_sw_entry" \
                -o "$_sw_dir/main.s" --target linux-x86_64 \
                --stdlib-root "$_sw_src_root" \
                $_sw_flags --cfg closed-executable-image \
                >"$_sw_dir/compile.log" 2>&1 || {
                cat "$_sw_dir/compile.log" >&2
                fail "failed to compile $_sw_name"
            }
            "$COMPILER" assemble "$_sw_dir/main.s" -o "$_sw_dir/main.o" \
                >"$_sw_dir/assemble.log" 2>&1 || {
                cat "$_sw_dir/assemble.log" >&2
                fail "failed to assemble $_sw_name"
            }
            rm -f "$_sw_dir/main.s"
            _sw_ar=
            if command -v nm >/dev/null 2>&1 && nm -u "$_sw_dir/main.o" 2>/dev/null | grep -Eq '[[:space:]]U[[:space:]]+(_tl_stdlib_|tl_abort_|tl_panic_|tl_oom_abort)'; then
                _sw_ar=$STDLIB_ARCHIVE
            elif [ "$_sw_name" != stage0_debug_hydrated ]; then
                _sw_ar=$STDLIB_ARCHIVE
            fi
            if [ -n "$_sw_ar" ]; then
                printf '%s\n%s\n' "$_sw_dir/main.o" "$_sw_ar" > "$_sw_dir/inputs.rsp"
            else
                printf '%s\n' "$_sw_dir/main.o" > "$_sw_dir/inputs.rsp"
            fi
            # Reference link via ld.bfd (or ld.lld if ld.bfd absent) to establish expected --version output
            _sw_ref_linker=ld.bfd
            [ -n "$LD_BFD_BIN" ] || _sw_ref_linker=ld.lld-1t
            rm -f "$_sw_dir/ref.bin"
            invoke_linker "$_sw_ref_linker" default none "$_sw_dir/inputs.rsp" "$_sw_dir/ref.bin" direct \
                >"$_sw_dir/ref.link.log" 2>&1 || {
                cat "$_sw_dir/ref.link.log" >&2
                fail "failed reference link for $_sw_name"
            }
            "$_sw_dir/ref.bin" --version </dev/null >"$_sw_dir/expected.stdout" 2>"$_sw_dir/ref.stderr" ||
                fail "staged reference binary failed --version for $_sw_name"
            grep -q '^typelisp' "$_sw_dir/expected.stdout" ||
                fail "unexpected --version output for $_sw_name: $(cat "$_sw_dir/expected.stdout")"
            printf '0\n' > "$_sw_dir/expected.exit"
            rm -f "$_sw_dir/ref.bin"
            printf 'real\n' > "$_sw_dir/kind"
            inspect_real_object_stats "$_sw_name" "$_sw_dir/main.o" "$_sw_ar" "$_sw_dir/stats.row"
            cat "$_sw_dir/stats.row" >> "$WORKLOADS_TSV"
            # Verify typelisp-static-elf-v1 fails cleanly on tl_backtrace_map_data for stage0_debug_hydrated
            if [ "$_sw_name" = stage0_debug_hydrated ]; then
                rm -f "$_sw_dir/probe.tl"
                _sw_pstatus=0
                invoke_linker typelisp-static-elf-v1 default "" "$_sw_dir/inputs.rsp" "$_sw_dir/probe.tl" direct \
                    >"$_sw_dir/probe.tl.stdout" 2>"$_sw_dir/probe.tl.stderr" || _sw_pstatus=$?
                rm -f "$_sw_dir/probe.tl"
                if [ "$_sw_pstatus" -eq 0 ] || ! grep -Fq 'tl_backtrace_map_data' "$_sw_dir/probe.tl.stderr"; then
                    bench_show_logs "$_sw_dir/probe.tl.stdout" "$_sw_dir/probe.tl.stderr"
                    fail "expected typelisp-static-elf-v1 to reject stage0_debug_hydrated on tl_backtrace_map_data"
                fi
                head -n 1 "$_sw_dir/probe.tl.stderr" > "$_sw_dir/tl-unsupported-reason.txt"
            fi
            ;;
        *)
            fail "cannot stage unknown workload $_sw_name"
            ;;
    esac
}

# Measure one (workload, variant) across all active linkers using interleaved
# round-robin warmup and timed runs.
benchmark_workload_variant() {
    _bwv_workload=$1
    _bwv_variant=$2
    _bwv_wdir="$STAGE_DIR/$_bwv_workload"
    _bwv_rsp="$_bwv_wdir/inputs.rsp"
    _bwv_kind=$(cat "$_bwv_wdir/kind")
    _bwv_exp_out="$_bwv_wdir/expected.stdout"
    _bwv_exp_exit="$_bwv_wdir/expected.exit"

    # Partition ACTIVE_LINKERS into supported vs unsupported for this (workload, variant)
    _bwv_supported=
    _bwv_sup_count=0
    _bwv_rem=$ACTIVE_LINKERS
    while [ -n "$_bwv_rem" ]; do
        case "$_bwv_rem" in
            *,*) _bwv_l=${_bwv_rem%%,*}; _bwv_rem=${_bwv_rem#*,} ;;
            *) _bwv_l=$_bwv_rem; _bwv_rem= ;;
        esac
        _bwv_unsup=
        if [ "$_bwv_l" = typelisp-static-elf-v1 ] && [ "$_bwv_workload" = stage0_debug_hydrated ]; then
            _bwv_unsup="unsupported ELF section: tl_backtrace_map_data"
        elif [ "$_bwv_l" = typelisp-static-elf-v1 ] && [ "$_bwv_variant" = full-dwarf ]; then
            _bwv_unsup="strips non-allocatable debug sections (see strip-debug variant)"
        fi
        if [ -n "$_bwv_unsup" ]; then
            printf '%s\t%s\t%s\t%s\tunsupported\t0\tn/a\tn/a\tn/a\tn/a\tn/a\tn/a\tn/a\tn/a\tn/a\tn/a\tn/a\t%s\n' \
                "$_bwv_workload" "$_bwv_variant" "$_bwv_l" "$CACHE_MODE" "$_bwv_unsup" \
                >> "$UNSUPPORTED_TSV"
            continue
        fi
        _bwv_supported="${_bwv_supported:+$_bwv_supported }$_bwv_l"
        _bwv_sup_count=$((_bwv_sup_count + 1))
    done

    [ "$_bwv_sup_count" -gt 0 ] || return 0

    echo "[benchmark-linker] benchmarking $_bwv_workload [$_bwv_variant] (warmup=$WARMUP runs=$RUNS cache=$CACHE_MODE linkers=$_bwv_sup_count)"

    # Helper to run one rotated round over $_bwv_supported
    # Warmup rounds (interleaved round-robin)
    _bwv_w=1
    while [ "$_bwv_w" -le "$WARMUP" ]; do
        _bwv_rot=$(((_bwv_w - 1) % _bwv_sup_count))
        _bwv_idx=0
        while [ "$_bwv_idx" -lt "$_bwv_sup_count" ]; do
            _bwv_pos=$(((_bwv_idx + _bwv_rot) % _bwv_sup_count + 1))
            _bwv_l=$(printf '%s\n' "$_bwv_supported" | awk -v p="$_bwv_pos" '{print $p}')
            _bwv_safe=$(bench_safe_name "${_bwv_workload}_${_bwv_variant}_${_bwv_l}")
            _bwv_out="$BIN_OUT_DIR/${_bwv_safe}.bin"
            _bwv_log="$LOG_DIR/${_bwv_safe}.warmup.$_bwv_w"
            if [ "$REMOVE_OUTPUT" -eq 1 ] || [ "$_bwv_l" = typelisp-static-elf-v1 ]; then
                rm -f "$_bwv_out"
            fi
            _bwv_bid=none
            [ "$_bwv_l" = typelisp-static-elf-v1 ] && _bwv_bid=
            invoke_linker "$_bwv_l" "$_bwv_variant" "$_bwv_bid" "$_bwv_rsp" "$_bwv_out" direct \
                >"$_bwv_log.stdout" 2>"$_bwv_log.stderr" || {
                bench_show_logs "$_bwv_log.stdout" "$_bwv_log.stderr"
                fail "warmup link failed for $_bwv_workload/$_bwv_variant/$_bwv_l"
            }
            if [ "$_bwv_w" -eq 1 ]; then
                verify_binary_parity "$_bwv_out" "$_bwv_kind" "$_bwv_exp_out" "$_bwv_exp_exit" "$_bwv_log.parity" ||
                    fail "warmup parity check failed for $_bwv_workload/$_bwv_variant/$_bwv_l"
            fi
            _bwv_idx=$((_bwv_idx + 1))
        done
        _bwv_w=$((_bwv_w + 1))
    done

    # Timed rounds (interleaved round-robin with rotated start order)
    _bwv_r=1
    while [ "$_bwv_r" -le "$RUNS" ]; do
        _bwv_rot=$(((_bwv_r - 1) % _bwv_sup_count))
        _bwv_idx=0
        while [ "$_bwv_idx" -lt "$_bwv_sup_count" ]; do
            _bwv_pos=$(((_bwv_idx + _bwv_rot) % _bwv_sup_count + 1))
            _bwv_l=$(printf '%s\n' "$_bwv_supported" | awk -v p="$_bwv_pos" '{print $p}')
            _bwv_safe=$(bench_safe_name "${_bwv_workload}_${_bwv_variant}_${_bwv_l}")
            _bwv_out="$BIN_OUT_DIR/${_bwv_safe}.bin"
            _bwv_log="$LOG_DIR/${_bwv_safe}.run.$_bwv_r"
            if [ "$REMOVE_OUTPUT" -eq 1 ] || [ "$_bwv_l" = typelisp-static-elf-v1 ]; then
                rm -f "$_bwv_out"
            fi
            if [ "$CACHE_MODE" = cold-drop ]; then
                drop_caches_once || fail "cold-drop failed before $_bwv_workload/$_bwv_variant/$_bwv_l run $_bwv_r"
            fi
            _bwv_bid=none
            [ "$_bwv_l" = typelisp-static-elf-v1 ] && _bwv_bid=
            rm -f "$_bwv_log.time"
            _bwv_t0=$(now_ns)
            invoke_linker "$_bwv_l" "$_bwv_variant" "$_bwv_bid" "$_bwv_rsp" "$_bwv_out" time "$_bwv_log.time" \
                >"$_bwv_log.stdout" 2>"$_bwv_log.stderr" || {
                bench_show_logs "$_bwv_log.stdout" "$_bwv_log.stderr"
                fail "timed link failed for $_bwv_workload/$_bwv_variant/$_bwv_l run $_bwv_r"
            }
            _bwv_t1=$(now_ns)
            # Mandatory execution & stdout/exit parity check OUTSIDE the timer!
            verify_binary_parity "$_bwv_out" "$_bwv_kind" "$_bwv_exp_out" "$_bwv_exp_exit" "$_bwv_log.parity" ||
                fail "parity check failed for $_bwv_workload/$_bwv_variant/$_bwv_l run $_bwv_r"
            _bwv_bytes=$(stat -c '%s' "$_bwv_out")
            _bwv_wall_ms=$(LC_ALL=C awk -v t0="$_bwv_t0" -v t1="$_bwv_t1" 'BEGIN { d = t1 - t0; if (d < 0) d = 0; printf "%.3f", d / 1000000.0 }')
            _bwv_metrics=$(LC_ALL=C awk -F '\t' '
                NR == 1 {
                    printf "%.3f\t%.3f\t%s\n", ($1 + 0) * 1000.0, ($2 + 0) * 1000.0, $3
                    ok = 1
                }
                END { if (!ok) exit 1 }
            ' "$_bwv_log.time") || fail "failed to parse GNU time output: $_bwv_log.time"
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tok\n' \
                "$_bwv_workload" "$_bwv_variant" "$_bwv_l" "$CACHE_MODE" "$_bwv_r" \
                "$_bwv_wall_ms" "$_bwv_metrics" "$_bwv_bytes" >> "$RUNS_TSV"
            _bwv_idx=$((_bwv_idx + 1))
        done
        _bwv_r=$((_bwv_r + 1))
    done

    # Separate 6-counter un-multiplexed perf stat pass (never wrapped with GNU time)
    if [ "$PERF_ENABLED" -eq 1 ]; then
        for _bwv_l in $_bwv_supported; do
            measure_linker_perf "$_bwv_workload" "$_bwv_variant" "$_bwv_l" "$_bwv_rsp" "$_bwv_kind" "$_bwv_exp_out" "$_bwv_exp_exit"
        done
    fi

    # Optional --phase-profile pass for typelisp-static-elf-v1 (separate from timed runs)
    if [ "$PHASE_PROFILE" -eq 1 ]; then
        case " $_bwv_supported " in
            *" typelisp-static-elf-v1 "*)
                measure_phase_profile "$_bwv_workload" "$_bwv_variant" "$_bwv_rsp" "$_bwv_kind" "$_bwv_exp_out" "$_bwv_exp_exit"
                ;;
        esac
    fi

    # Optional --build-id-sensitivity pass
    if [ "$BUILD_ID_SENSITIVITY" -eq 1 ]; then
        measure_build_id_sensitivity "$_bwv_workload" "$_bwv_variant" "$_bwv_supported" "$_bwv_rsp" "$_bwv_kind" "$_bwv_exp_out" "$_bwv_exp_exit"
    fi
}

measure_linker_perf() {
    _mlp_workload=$1
    _mlp_variant=$2
    _mlp_linker=$3
    _mlp_rsp=$4
    _mlp_kind=$5
    _mlp_exp_out=$6
    _mlp_exp_exit=$7
    _mlp_safe=$(bench_safe_name "${_mlp_workload}_${_mlp_variant}_${_mlp_linker}")
    _mlp_out="$BIN_OUT_DIR/${_mlp_safe}.perf.bin"
    _mlp_log="$LOG_DIR/${_mlp_safe}.perf"
    _mlp_samples="$_mlp_log.samples"
    : > "$_mlp_samples"
    _mlp_bid=none
    [ "$_mlp_linker" = typelisp-static-elf-v1 ] && _mlp_bid=

    _mlp_r=1
    while [ "$_mlp_r" -le "$PERF_RUNS" ]; do
        _mlp_rem=$BENCH_CYCLES_GROUPS
        _mlp_gi=0
        while [ -n "$_mlp_rem" ]; do
            case "$_mlp_rem" in
                *\;*) _mlp_grp=${_mlp_rem%%\;*}; _mlp_rem=${_mlp_rem#*\;} ;;
                *) _mlp_grp=$_mlp_rem; _mlp_rem= ;;
            esac
            _mlp_gi=$((_mlp_gi + 1))
            _mlp_stat="$_mlp_log.$_mlp_r.g$_mlp_gi.stat"
            _mlp_sout="$_mlp_log.$_mlp_r.g$_mlp_gi.stdout"
            _mlp_serr="$_mlp_log.$_mlp_r.g$_mlp_gi.stderr"
            if [ "$REMOVE_OUTPUT" -eq 1 ] || [ "$_mlp_linker" = typelisp-static-elf-v1 ]; then
                rm -f "$_mlp_out"
            fi
            if [ "$CACHE_MODE" = cold-drop ]; then
                drop_caches_once || fail "cold-drop failed before perf run"
            fi
            rm -f "$_mlp_stat"
            invoke_linker "$_mlp_linker" "$_mlp_variant" "$_mlp_bid" "$_mlp_rsp" "$_mlp_out" \
                perf "$_mlp_stat" "$_mlp_grp" >"$_mlp_sout" 2>"$_mlp_serr" || {
                bench_show_logs "$_mlp_sout" "$_mlp_serr" "$_mlp_stat"
                fail "perf stat link failed for $_mlp_workload/$_mlp_variant/$_mlp_linker run $_mlp_r group $_mlp_gi"
            }
            if ! bench_cycles_parse "$_mlp_grp" "$_mlp_stat" >/dev/null; then
                bench_show_logs "$_mlp_stat" "$_mlp_serr"
                fail "missing or multiplexed perf counters ($_mlp_grp) for $_mlp_workload/$_mlp_variant/$_mlp_linker run $_mlp_r"
            fi
            verify_binary_parity "$_mlp_out" "$_mlp_kind" "$_mlp_exp_out" "$_mlp_exp_exit" "$_mlp_log.$_mlp_r.g$_mlp_gi.parity" ||
                fail "perf-run parity check failed for $_mlp_workload/$_mlp_variant/$_mlp_linker"
        done
        _mlp_counts=$(
            _mlp_i=1
            set --
            while [ "$_mlp_i" -le "$_mlp_gi" ]; do
                set -- "$@" "$_mlp_log.$_mlp_r.g$_mlp_i.stat"
                _mlp_i=$((_mlp_i + 1))
            done
            bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$@"
        ) || fail "failed to merge perf counter groups for $_mlp_workload/$_mlp_variant/$_mlp_linker run $_mlp_r"
        printf '%s\n' "$_mlp_counts" >> "$_mlp_samples"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$_mlp_workload" "$_mlp_variant" "$_mlp_linker" "$CACHE_MODE" "$_mlp_r" "$_mlp_counts" \
            >> "$PERF_RUNS_TSV"
        _mlp_r=$((_mlp_r + 1))
    done

    LC_ALL=C awk -F '\t' -v w="$_mlp_workload" -v v="$_mlp_variant" -v l="$_mlp_linker" -v cm="$CACHE_MODE" '
        function median(arr, n,    i, j, tmp) {
            for (i = 2; i <= n; i++) {
                tmp = arr[i]; j = i - 1
                while (j >= 1 && arr[j] > tmp) { arr[j + 1] = arr[j]; j-- }
                arr[j + 1] = tmp
            }
            return (arr[int((n + 1) / 2)] + arr[int((n + 2) / 2)]) / 2
        }
        {
            cyc[NR] = $1 + 0; ins[NR] = $2 + 0; br[NR] = $3 + 0
            brm[NR] = $4 + 0; l1d[NR] = $5 + 0; l1i[NR] = $6 + 0
        }
        END {
            if (NR == 0) exit 1
            m_cyc = sprintf("%.0f", median(cyc, NR)) + 0
            m_ins = sprintf("%.0f", median(ins, NR)) + 0
            m_br  = sprintf("%.0f", median(br, NR)) + 0
            m_brm = sprintf("%.0f", median(brm, NR)) + 0
            m_l1d = sprintf("%.0f", median(l1d, NR)) + 0
            m_l1i = sprintf("%.0f", median(l1i, NR)) + 0
            ipc = (m_cyc > 0) ? sprintf("%.4f", m_ins / m_cyc) : "n/a"
            brp = (m_br > 0) ? sprintf("%.4f", 100.0 * m_brm / m_br) : "n/a"
            printf "%s\t%s\t%s\t%s\t%d\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%s\t%s\n", \
                w, v, l, cm, NR, m_cyc, cyc[1], cyc[NR], m_ins, m_br, m_brm, m_l1d, m_l1i, ipc, brp
        }
    ' "$_mlp_samples" >> "$PERF_SUMMARY_TSV"
}

measure_phase_profile() {
    _mpp_workload=$1
    _mpp_variant=$2
    _mpp_rsp=$3
    _mpp_kind=$4
    _mpp_exp_out=$5
    _mpp_exp_exit=$6
    _mpp_safe=$(bench_safe_name "${_mpp_workload}_${_mpp_variant}")
    _mpp_out="$BIN_OUT_DIR/${_mpp_safe}.phase.bin"
    _mpp_ref="$BIN_OUT_DIR/${_mpp_safe}_typelisp-static-elf-v1.bin"
    _mpp_log="$LOG_DIR/${_mpp_safe}.phase"
    rm -f "$_mpp_out"
    invoke_linker typelisp-static-elf-v1 "$_mpp_variant" "" "$_mpp_rsp" "$_mpp_out" phase \
        >"$_mpp_log.stdout" 2>"$_mpp_log.stderr" || {
        bench_show_logs "$_mpp_log.stdout" "$_mpp_log.stderr"
        fail "phase-profile link failed for $_mpp_workload/$_mpp_variant"
    }
    verify_binary_parity "$_mpp_out" "$_mpp_kind" "$_mpp_exp_out" "$_mpp_exp_exit" "$_mpp_log.parity" ||
        fail "phase-profile parity failed for $_mpp_workload/$_mpp_variant"
    if [ -f "$_mpp_ref" ]; then
        cmp -s "$_mpp_ref" "$_mpp_out" ||
            fail "phase-profile binary differs from normal-mode binary for $_mpp_workload/$_mpp_variant"
    fi
    LC_ALL=C awk -F '\t' -v w="$_mpp_workload" -v v="$_mpp_variant" '
        NR == 1 {
            if ($1 != "phase" || $2 != "ms") exit 1
            next
        }
        NF == 2 {
            p[++n] = $1
            ms[n] = $2 + 0.0
            raw[n] = $2
            if ($1 == "total") tot = $2 + 0.0
        }
        END {
            if (n == 0) exit 1
            for (i = 1; i <= n; i++) {
                pct = (tot > 0) ? sprintf("%.1f", 100.0 * ms[i] / tot) : "0.0"
                printf "%s\t%s\t%s\t%s\t%s\n", w, v, p[i], raw[i], pct
            }
        }
    ' "$_mpp_log.stderr" >> "$PHASE_PROFILE_TSV" || {
        bench_show_logs "$_mpp_log.stderr"
        fail "failed to parse --phase-profile output for $_mpp_workload/$_mpp_variant"
    }
}

measure_build_id_sensitivity() {
    _mbis_workload=$1
    _mbis_variant=$2
    _mbis_supported=$3
    _mbis_rsp=$4
    _mbis_kind=$5
    _mbis_exp_out=$6
    _mbis_exp_exit=$7
    _mbis_runs=$RUNS
    [ "$_mbis_runs" -le 3 ] || _mbis_runs=3
    echo "[benchmark-linker] build-id sensitivity for $_mbis_workload [$_mbis_variant] (runs=$_mbis_runs)"
    for _mbis_l in $_mbis_supported; do
        for _mbis_style in none sha1 fast sha256; do
            if ! linker_supports_build_id "$_mbis_l" "$_mbis_style"; then
                printf '%s\t%s\t%s\t%s\tunsupported\t0\tn/a\tn/a\tn/a\n' \
                    "$_mbis_workload" "$_mbis_variant" "$_mbis_l" "$_mbis_style" \
                    >> "$BUILD_ID_TSV"
                continue
            fi
            _mbis_safe=$(bench_safe_name "${_mbis_workload}_${_mbis_variant}_${_mbis_l}_${_mbis_style}")
            _mbis_out="$BIN_OUT_DIR/${_mbis_safe}.bid.bin"
            _mbis_log="$LOG_DIR/${_mbis_safe}.bid"
            _mbis_vals="$_mbis_log.vals"
            : > "$_mbis_vals"
            _mbis_bid_flag=$_mbis_style
            [ "$_mbis_l" = typelisp-static-elf-v1 ] && _mbis_bid_flag=
            _mbis_r=1
            while [ "$_mbis_r" -le "$_mbis_runs" ]; do
                if [ "$REMOVE_OUTPUT" -eq 1 ] || [ "$_mbis_l" = typelisp-static-elf-v1 ]; then
                    rm -f "$_mbis_out"
                fi
                if [ "$CACHE_MODE" = cold-drop ]; then
                    drop_caches_once || fail "cold-drop failed in build-id sensitivity"
                fi
                _mbis_t0=$(now_ns)
                invoke_linker "$_mbis_l" "$_mbis_variant" "$_mbis_bid_flag" "$_mbis_rsp" "$_mbis_out" \
                    time "$_mbis_log.$_mbis_r.time" >"$_mbis_log.$_mbis_r.stdout" 2>"$_mbis_log.$_mbis_r.stderr" || {
                    bench_show_logs "$_mbis_log.$_mbis_r.stdout" "$_mbis_log.$_mbis_r.stderr"
                    fail "build-id sensitivity link failed for $_mbis_workload/$_mbis_variant/$_mbis_l/$_mbis_style"
                }
                _mbis_t1=$(now_ns)
                verify_binary_parity "$_mbis_out" "$_mbis_kind" "$_mbis_exp_out" "$_mbis_exp_exit" "$_mbis_log.$_mbis_r.parity" ||
                    fail "build-id sensitivity parity failed for $_mbis_workload/$_mbis_variant/$_mbis_l/$_mbis_style"
                LC_ALL=C awk -v t0="$_mbis_t0" -v t1="$_mbis_t1" '
                    NR == 1 {
                        d = t1 - t0; if (d < 0) d = 0
                        printf "%.3f\t%s\n", d / 1000000.0, $3
                    }
                ' "$_mbis_log.$_mbis_r.time" >> "$_mbis_vals"
                _mbis_r=$((_mbis_r + 1))
            done
            _mbis_note=ok
            [ "$_mbis_l" = typelisp-static-elf-v1 ] && _mbis_note="sha256+verify"
            LC_ALL=C awk -F '\t' -v w="$_mbis_workload" -v v="$_mbis_variant" \
                -v l="$_mbis_l" -v s="$_mbis_style" -v st="$_mbis_note" '
                function median(arr, n,    i, j, tmp) {
                    for (i = 2; i <= n; i++) {
                        tmp = arr[i]; j = i - 1
                        while (j >= 1 && arr[j] > tmp) { arr[j + 1] = arr[j]; j-- }
                        arr[j + 1] = tmp
                    }
                    return (arr[int((n + 1) / 2)] + arr[int((n + 2) / 2)]) / 2
                }
                { wall[NR] = $1 + 0.0; rss[NR] = $2 + 0 }
                END {
                    mw = median(wall, NR)
                    mr = median(rss, NR)
                    printf "%s\t%s\t%s\t%s\t%s\t%d\t%.3f\t%.3f\t%.0f\n", \
                        w, v, l, s, st, NR, mw, wall[1], mr
                }
            ' "$_mbis_vals" >> "$BUILD_ID_TSV"
        done
    done
}

build_summary_tsv_and_md() {
    LC_ALL=C awk -F '\t' '
        function sort_arr(arr, n,    i, j, tmp) {
            for (i = 2; i <= n; i++) {
                tmp = arr[i]; j = i - 1
                while (j >= 1 && arr[j] > tmp) { arr[j + 1] = arr[j]; j-- }
                arr[j + 1] = tmp
            }
        }
        function median_sorted(arr, n) {
            return (arr[int((n + 1) / 2)] + arr[int((n + 2) / 2)]) / 2.0
        }
        BEGIN {
            printf "workload\tvariant\tlinker\tcache_mode\tstatus\truns\tmedian_wall_ms\tmin_wall_ms\tmax_wall_ms\tmean_wall_ms\tstddev_wall_ms\tmedian_user_ms\tmedian_sys_ms\tmedian_rss_kib\toutput_bytes\tspeedup_vs_typelisp_x\tratio_vs_bfd_x\tnote\n"
        }
        NR == 1 { next }
        {
            key = $1 SUBSEP $2 SUBSEP $3 SUBSEP $4
            if (!(key in cnt)) order[++nk] = key
            c = ++cnt[key]
            w_val[key, c] = $6 + 0.0
            u_val[key, c] = $7 + 0.0
            s_val[key, c] = $8 + 0.0
            r_val[key, c] = $9 + 0.0
            ob[key] = $10
        }
        END {
            for (k = 1; k <= nk; k++) {
                key = order[k]
                n = cnt[key]
                split(key, f, SUBSEP)
                sum = 0.0
                for (i = 1; i <= n; i++) {
                    wa[i] = w_val[key, i]; sum += wa[i]
                    ua[i] = u_val[key, i]
                    sa[i] = s_val[key, i]
                    ra[i] = r_val[key, i]
                }
                sort_arr(wa, n); sort_arr(ua, n); sort_arr(sa, n); sort_arr(ra, n)
                med_w[key] = median_sorted(wa, n)
                min_w[key] = wa[1]
                max_w[key] = wa[n]
                mean = sum / n
                mean_w[key] = mean
                sq = 0.0
                for (i = 1; i <= n; i++) sq += (wa[i] - mean) * (wa[i] - mean)
                sd_w[key] = (n > 1) ? sqrt(sq / (n - 1)) : 0.0
                med_u[key] = median_sorted(ua, n)
                med_s[key] = median_sorted(sa, n)
                med_r[key] = median_sorted(ra, n)
                wv = f[1] SUBSEP f[2] SUBSEP f[4]
                if (f[3] == "typelisp-static-elf-v1") tl_med[wv] = med_w[key]
                if (f[3] == "ld.bfd") bfd_med[wv] = med_w[key]
            }
            for (k = 1; k <= nk; k++) {
                key = order[k]
                split(key, f, SUBSEP)
                wv = f[1] SUBSEP f[2] SUBSEP f[4]
                sp_tl = (wv in tl_med && med_w[key] > 0) ? sprintf("%.2f", tl_med[wv] / med_w[key]) : "n/a"
                r_bfd = (wv in bfd_med && bfd_med[wv] > 0) ? sprintf("%.2f", med_w[key] / bfd_med[wv]) : "n/a"
                printf "%s\t%s\t%s\t%s\tok\t%d\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.0f\t%s\t%s\t%s\t-\n", \
                    f[1], f[2], f[3], f[4], cnt[key], \
                    med_w[key], min_w[key], max_w[key], mean_w[key], sd_w[key], \
                    med_u[key], med_s[key], med_r[key], ob[key], sp_tl, r_bfd
            }
        }
    ' "$RUNS_TSV" > "$SUMMARY_TSV"
    if [ -s "$UNSUPPORTED_TSV" ]; then
        cat "$UNSUPPORTED_TSV" >> "$SUMMARY_TSV"
    fi

    # Markdown summary
    {
        printf '# Linux x86-64 Static ELF Linker Benchmark Summary\n\n'
        printf '## Environment & Methodology\n\n'
        printf '| Key | Value |\n|---|---|\n'
        awk -F '\t' 'NR > 1 { printf "| %s | `%s` |\n", $1, $2 }' "$METADATA_TSV"
        printf '\n## Workloads\n\n'
        printf '| Workload | `.o` | `.a` | Archive Members | Live Members | Input Bytes | DWARF Bytes | DWARF %% | Symbols | Relocs | DWARF Relocs | COMDAT | TLS | Abort Sites |\n'
        printf '|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n'
        awk -F '\t' 'NR > 1 { printf "| %s | %s | %s | %s | %s | %s | %s | %s%% | %s | %s | %s | %s | %s | %s |\n", $1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14 }' "$WORKLOADS_TSV"

        printf '\n## Wall Time & Peak RSS (Interleaved Round-Robin)\n\n'
        printf '| Workload | Variant | Linker | Status | Runs | Median Wall (ms) | Min | Max | Mean | Stddev | User (ms) | Sys (ms) | Peak RSS (KiB) | Output (B) | vs TypeLisp | vs ld.bfd | Note |\n'
        printf '|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|\n'
        awk -F '\t' 'NR > 1 { printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n", $1,$2,$3,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18 }' "$SUMMARY_TSV"

        if [ -f "$PERF_SUMMARY_TSV" ] && [ "$(wc -l < "$PERF_SUMMARY_TSV")" -gt 1 ]; then
            printf '\n## Hardware Performance Counters (Un-multiplexed 6-Event `perf stat`)\n\n'
            printf '| Workload | Variant | Linker | Runs | Median Cycles | Median Instructions | IPC | Branches | Branch Misses | Branch Miss %% | L1D Misses | L1I Misses |\n'
            printf '|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n'
            awk -F '\t' 'NR > 1 { printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n", $1,$2,$3,$5,$6,$9,$14,$10,$11,$15,$12,$13 }' "$PERF_SUMMARY_TSV"
        fi

        if [ -f "$PHASE_PROFILE_TSV" ] && [ "$(wc -l < "$PHASE_PROFILE_TSV")" -gt 1 ]; then
            printf '\n## `typelisp-static-elf-v1` Phase Profile\n\n'
            printf '| Workload | Variant | Phase | Time (ms) | Share of Total |\n'
            printf '|---|---|---|---:|---:|\n'
            awk -F '\t' 'NR > 1 { printf "| %s | %s | `%s` | %s | %s%% |\n", $1,$2,$3,$4,$5 }' "$PHASE_PROFILE_TSV"
        fi

        if [ -f "$BUILD_ID_TSV" ] && [ "$(wc -l < "$BUILD_ID_TSV")" -gt 1 ]; then
            printf '\n## Build-ID Sensitivity\n\n'
            printf '| Workload | Variant | Linker | Build-ID Style | Status | Runs | Median Wall (ms) | Min Wall (ms) | Median RSS (KiB) |\n'
            printf '|---|---|---|---|---|---:|---:|---:|---:|\n'
            awk -F '\t' 'NR > 1 { printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s |\n", $1,$2,$3,$4,$5,$6,$7,$8,$9 }' "$BUILD_ID_TSV"
        fi
    } > "$SUMMARY_MD"
}

write_metadata() {
    {
        printf 'key\tvalue\n'
        printf 'compiler\t%s\n' "$COMPILER"
        printf 'compiler_version\t%s\n' "$("$COMPILER" --version 2>/dev/null | head -n 1 || echo unknown)"
        printf 'cpu_model\t%s\n' "$(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1)"
        printf 'kernel\t%s\n' "$(uname -r)"
        printf 'output_fs_type\t%s\n' "$OUT_FS_TYPE"
        printf 'cache_mode\t%s\n' "$CACHE_MODE"
        printf 'remove_output_before_run\t%s\n' "$REMOVE_OUTPUT"
        printf 'warmup_runs\t%s\n' "$WARMUP"
        printf 'timed_runs\t%s\n' "$RUNS"
        printf 'active_linkers\t%s\n' "$ACTIVE_LINKERS"
        printf 'ld_bfd_version\t%s\n' "$([ -n "$LD_BFD_BIN" ] && "$LD_BFD_BIN" --version | head -n 1 || echo unavailable)"
        printf 'ld_lld_version\t%s\n' "$([ -n "$LD_LLD_BIN" ] && "$LD_LLD_BIN" --version | head -n 1 || echo unavailable)"
        printf 'ld_gold_version\t%s\n' "$([ -n "$LD_GOLD_BIN" ] && "$LD_GOLD_BIN" --version | head -n 1 || echo unavailable)"
        printf 'gnu_time\t%s\n' "$("$TIME_BIN" --version 2>&1 | head -n 1 || printf '%s' "$TIME_BIN")"
        printf 'perf_enabled\t%s\n' "$PERF_ENABLED"
        if [ "$PERF_ENABLED" -eq 1 ]; then
            printf 'perf_groups\t%s\n' "$BENCH_CYCLES_GROUPS"
            printf 'perf_runs\t%s\n' "$PERF_RUNS"
        fi
        printf 'baseline_build_id\thost=--build-id=none; typelisp-static-elf-v1=sha256+verify\n'
    } > "$METADATA_TSV"
}

init_perf_if_requested() {
    PERF_ENABLED=0
    BENCH_PERF=
    BENCH_CYCLES_GROUPS=
    [ "$PERF_MODE" != off ] || return 0
    BENCH_PERF=$(command -v perf 2>/dev/null || true)
    if [ -n "$BENCH_PERF" ] && bench_cycles_select_groups "$LOG_DIR/perf-probe" /bin/true; then
        PERF_ENABLED=1
        printf 'workload\tvariant\tlinker\tcache_mode\trun\tcycles\tinstructions\tbranches\tbranch_misses\tl1d_misses\tl1i_misses\n' \
            > "$PERF_RUNS_TSV"
        printf 'workload\tvariant\tlinker\tcache_mode\truns\tmedian_cycles\tmin_cycles\tmax_cycles\tmedian_instructions\tmedian_branches\tmedian_branch_misses\tmedian_l1d_misses\tmedian_l1i_misses\tipc\tbranch_miss_pct\n' \
            > "$PERF_SUMMARY_TSV"
        return 0
    fi
    if [ "$PERF_MODE" = require ]; then
        fail "--perf requested, but perf stat could not count $BENCH_CYCLES_EVENTS with 100% coverage"
    fi
    echo "[benchmark-linker] perf 6-counter PMU unavailable on this host; skipping perf pass" >&2
}

run_self_test() {
    resolve_compiler
    resolve_time_bin
    detect_host_linkers

    _st_root="$ROOT/target/exp/linker-bench-self-test"
    mkdir -p "$_st_root"
    _st_dir=$(mktemp -d "$_st_root/run.XXXXXXXX")
    trap 'rm -rf "$_st_dir"' EXIT

    echo "[benchmark-linker] self-test 1/7: tmpfs/ramfs guard"
    (
        fs_type_of_path() { printf 'tmpfs\n'; }
        if guard_output_filesystem "$_st_dir/fake-tmpfs" 0 2>/dev/null; then
            exit 1
        fi
        guard_output_filesystem "$_st_dir/fake-tmpfs" 1 || exit 1
    ) || fail "tmpfs guard subshell check failed"
    (
        fs_type_of_path() { printf 'ramfs\n'; }
        if guard_output_filesystem "$_st_dir/fake-ramfs" 0 2>/dev/null; then
            exit 1
        fi
        guard_output_filesystem "$_st_dir/fake-ramfs" 1 || exit 1
    ) || fail "ramfs guard subshell check failed"
    if [ "$(fs_type_of_path /tmp)" = tmpfs ] || [ "$(fs_type_of_path /tmp)" = ramfs ]; then
        if guard_output_filesystem /tmp/linker-bench-must-not-create 0 2>/dev/null; then
            fail "tmpfs guard failed to reject /tmp without --allow-tmpfs"
        fi
        [ ! -e /tmp/linker-bench-must-not-create ] || fail "tmpfs guard created path in /tmp"
        guard_output_filesystem /tmp/linker-bench-must-not-create 1 ||
            fail "tmpfs guard rejected /tmp even with --allow-tmpfs"
    fi
    if [ "$(fs_type_of_path /dev/shm)" = tmpfs ]; then
        if guard_output_filesystem /dev/shm/linker-bench-must-not-create 0 2>/dev/null; then
            fail "tmpfs guard failed to reject /dev/shm without --allow-tmpfs"
        fi
    fi

    echo "[benchmark-linker] self-test 2/7: build driver.tl & gen.tl at --opt-level 2"
    build_bench_tools "$_st_dir/bin"

    echo "[benchmark-linker] self-test 3/7: deterministic synth_smoke generation"
    "$GEN_BIN" smoke "$_st_dir/smoke-a"
    "$GEN_BIN" smoke "$_st_dir/smoke-b"
    for _st_f in obj_0000.o obj_0007.o lib_0.a expected.stdout expected.exit workload-stats.tsv; do
        cmp -s "$_st_dir/smoke-a/$_st_f" "$_st_dir/smoke-b/$_st_f" ||
            fail "non-deterministic generator output in $_st_f"
    done

    echo "[benchmark-linker] self-test 4/7: fail-closed unknown flags & bad-output parity"
    for _st_bad in "--bogus-flag" "-z bogus" "-e not_tl_start" "--build-id=none"; do
        # shellcheck disable=SC2086
        if "$DRIVER_BIN" -static $_st_bad "$_st_dir/smoke-a/obj_0000.o" -o "$_st_dir/bad.bin" 2>/dev/null; then
            fail "driver accepted invalid flag: $_st_bad"
        fi
        [ ! -e "$_st_dir/bad.bin" ] || fail "driver wrote output on invalid flag: $_st_bad"
    done
    cat > "$_st_dir/bad-stdout.sh" <<'BADSH'
#!/bin/sh
printf 'ok 0000000000000000\n'
exit 42
BADSH
    chmod +x "$_st_dir/bad-stdout.sh"
    if verify_binary_parity "$_st_dir/bad-stdout.sh" synth "$_st_dir/smoke-a/expected.stdout" "$_st_dir/smoke-a/expected.exit" "$_st_dir/bad-out" 2>/dev/null; then
        fail "parity verifier accepted wrong stdout"
    fi
    printf '#!/bin/sh\ncat "%s"\nexit 1\n' "$_st_dir/smoke-a/expected.stdout" > "$_st_dir/bad-exit-run.sh"
    chmod +x "$_st_dir/bad-exit-run.sh"
    if verify_binary_parity "$_st_dir/bad-exit-run.sh" synth "$_st_dir/smoke-a/expected.stdout" "$_st_dir/smoke-a/expected.exit" "$_st_dir/bad-ex" 2>/dev/null; then
        fail "parity verifier accepted wrong exit code"
    fi

    echo "[benchmark-linker] self-test 5/7: perf 6-counter parser & split-group fixtures"
    bench_cycles_self_test "$_st_dir/perf-fixtures"

    echo "[benchmark-linker] self-test 6/7: end-to-end smoke link, output removal, phase-profile, build-id sensitivity"
    OUT_DIR="$_st_dir/out"
    STAGE_DIR="$OUT_DIR/stage"
    BIN_OUT_DIR="$OUT_DIR/bin-out"
    LOG_DIR="$OUT_DIR/logs"
    mkdir -p "$STAGE_DIR" "$BIN_OUT_DIR" "$LOG_DIR"
    OUT_FS_TYPE=$(fs_type_of_path "$OUT_DIR")
    RUNS_TSV="$OUT_DIR/runs.tsv"
    SUMMARY_TSV="$OUT_DIR/summary.tsv"
    UNSUPPORTED_TSV="$OUT_DIR/unsupported.tsv"
    WORKLOADS_TSV="$OUT_DIR/workloads.tsv"
    METADATA_TSV="$OUT_DIR/metadata.tsv"
    PERF_RUNS_TSV="$OUT_DIR/perf-runs.tsv"
    PERF_SUMMARY_TSV="$OUT_DIR/perf-summary.tsv"
    PHASE_PROFILE_TSV="$OUT_DIR/phase-profile.tsv"
    BUILD_ID_TSV="$OUT_DIR/build-id-sensitivity.tsv"
    SUMMARY_MD="$OUT_DIR/summary.md"

    printf 'workload\tvariant\tlinker\tcache_mode\trun\twall_ms\tuser_ms\tsys_ms\tmax_rss_kib\toutput_bytes\tstatus\n' > "$RUNS_TSV"
    printf 'workload\tobjects\tarchives\tarchive_members\tlive_archive_members\ttotal_input_bytes\tdwarf_bytes\tdwarf_pct\tsymbols\trelocs\tdwarf_relocs\tcomdat_groups\ttls_vars\tabort_sites\n' > "$WORKLOADS_TSV"
    printf 'workload\tvariant\tphase\tms\tpct_of_total\n' > "$PHASE_PROFILE_TSV"
    printf 'workload\tvariant\tlinker\tbuild_id_style\tstatus\truns\tmedian_wall_ms\tmin_wall_ms\tmedian_rss_kib\n' > "$BUILD_ID_TSV"
    : > "$UNSUPPORTED_TSV"

    # Pre-seed stale output file for typelisp-static-elf-v1 to prove output removal works!
    printf 'stale-output-must-be-removed\n' > "$BIN_OUT_DIR/synth_smoke_default_typelisp-static-elf-v1.bin"

    WARMUP=1
    RUNS=2
    PERF_ENABLED=0
    PHASE_PROFILE=1
    BUILD_ID_SENSITIVITY=1
    REMOVE_OUTPUT=1
    CACHE_MODE=warm
    stage_workload synth_smoke
    write_metadata
    benchmark_workload_variant synth_smoke default
    build_summary_tsv_and_md

    echo "[benchmark-linker] self-test 7/7: verify phase-profile phases & summary tables"
    for _st_phase in io_read_objs elf_parse_objs graph_consume_objs io_read_archives extract_archives gc_select layout_plan tables_build render_total verify_structure build_id_verify publish_write; do
        awk -F '\t' -v p="$_st_phase" '
            $1 == "synth_smoke" && $3 == p && $4 ~ /^[0-9]+\.[0-9]{3}$/ { found = 1 }
            END { exit found ? 0 : 1 }
        ' "$PHASE_PROFILE_TSV" || fail "missing or invalid phase-profile entry for $_st_phase"
    done
    awk -F '\t' 'NR > 1 && $1 == "synth_smoke" && $3 == "typelisp-static-elf-v1" && $5 == "ok" && $6 == 2 { ok = 1 } END { exit ok ? 0 : 1 }' \
        "$SUMMARY_TSV" || fail "missing typelisp-static-elf-v1 row in summary.tsv"
    [ -s "$SUMMARY_MD" ] || fail "summary.md was not written"
    [ -s "$BUILD_ID_TSV" ] || fail "build-id-sensitivity.tsv was not written"
    echo "[benchmark-linker] self-test passed (linkers: $ACTIVE_LINKERS)"
}

if [ "$SELF_TEST" -eq 1 ]; then
    run_self_test
    exit 0
fi

# Normal benchmark execution
resolve_compiler
resolve_time_bin
guard_output_filesystem "$OUT_DIR" "$ALLOW_TMPFS"
verify_cache_mode
detect_host_linkers
expand_workloads "$WORKLOADS_ARG"

case "$OUT_DIR" in
    /*) ;;
    *) OUT_DIR="$ROOT/$OUT_DIR" ;;
esac
STAGE_DIR="$OUT_DIR/stage"
TOOL_DIR="$OUT_DIR/tools"
BIN_OUT_DIR="$OUT_DIR/bin-out"
LOG_DIR="$OUT_DIR/logs"
rm -rf "$BIN_OUT_DIR" "$LOG_DIR"
mkdir -p "$STAGE_DIR" "$TOOL_DIR" "$BIN_OUT_DIR" "$LOG_DIR"

RUNS_TSV="$OUT_DIR/runs.tsv"
SUMMARY_TSV="$OUT_DIR/summary.tsv"
UNSUPPORTED_TSV="$OUT_DIR/unsupported.tsv"
WORKLOADS_TSV="$OUT_DIR/workloads.tsv"
METADATA_TSV="$OUT_DIR/metadata.tsv"
PERF_RUNS_TSV="$OUT_DIR/perf-runs.tsv"
PERF_SUMMARY_TSV="$OUT_DIR/perf-summary.tsv"
PHASE_PROFILE_TSV="$OUT_DIR/phase-profile.tsv"
BUILD_ID_TSV="$OUT_DIR/build-id-sensitivity.tsv"
SUMMARY_MD="$OUT_DIR/summary.md"

printf 'workload\tvariant\tlinker\tcache_mode\trun\twall_ms\tuser_ms\tsys_ms\tmax_rss_kib\toutput_bytes\tstatus\n' > "$RUNS_TSV"
printf 'workload\tobjects\tarchives\tarchive_members\tlive_archive_members\ttotal_input_bytes\tdwarf_bytes\tdwarf_pct\tsymbols\trelocs\tdwarf_relocs\tcomdat_groups\ttls_vars\tabort_sites\n' > "$WORKLOADS_TSV"
: > "$UNSUPPORTED_TSV"
if [ "$PHASE_PROFILE" -eq 1 ]; then
    printf 'workload\tvariant\tphase\tms\tpct_of_total\n' > "$PHASE_PROFILE_TSV"
fi
if [ "$BUILD_ID_SENSITIVITY" -eq 1 ]; then
    printf 'workload\tvariant\tlinker\tbuild_id_style\tstatus\truns\tmedian_wall_ms\tmin_wall_ms\tmedian_rss_kib\n' > "$BUILD_ID_TSV"
fi

build_bench_tools "$TOOL_DIR"
init_perf_if_requested
write_metadata

_main_rem=$ACTIVE_WORKLOADS
while [ -n "$_main_rem" ]; do
    case "$_main_rem" in
        *,*) _main_w=${_main_rem%%,*}; _main_rem=${_main_rem#*,} ;;
        *) _main_w=$_main_rem; _main_rem= ;;
    esac
    [ -n "$_main_w" ] || continue
    stage_workload "$_main_w"
    if [ "$_main_w" = synth_debug_large ]; then
        benchmark_workload_variant "$_main_w" strip-debug
        benchmark_workload_variant "$_main_w" full-dwarf
    else
        benchmark_workload_variant "$_main_w" default
    fi
done

build_summary_tsv_and_md
echo "[benchmark-linker] complete: $SUMMARY_MD"
cat "$SUMMARY_TSV"
