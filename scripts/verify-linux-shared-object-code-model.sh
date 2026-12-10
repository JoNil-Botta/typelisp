#!/usr/bin/env sh
set -eu

# verify-linux-shared-object-code-model.sh - gate for the Linux shared-object
# code model (#8257).
#
# Default-level Linux rows of tests/integration/manifest.d/*.manifest are
# compiled with TYPELISP_BACKEND_CODE_MODEL=shared-object. Linkable sources use
# the integration staging layout and run in parallel `compile --batch` jobs.
# Pinned raw-thread cases compile from the source tree and must fail with the
# admission diagnostic.
# Each accepted object is linked with both `cc -shared` and `ld -shared`,
# and readelf must show:
#   - no R_X86_64_TPOFF32 (local-exec TLS) relocation in the object;
#   - no TEXTREL in the DSO, and DF_STATIC_TLS set;
#   - no dynamic symbol the DSO defines: nothing TypeLisp is exported.
# Then tests/shared-object/worker.tl is linked with a C shim into a DSO that a
# C driver dlopens and calls from two threads at once; this script writes both.
#
# The executable code model is untouched by the variable; the integration and
# fixpoint gates cover its output.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

case "$(uname -s)" in
    Linux*) ;;
    *)
        echo "the shared-object code model gate runs on Linux only" >&2
        exit 1
        ;;
esac

. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
. "$ROOT/scripts/lib-integration-deps.sh"
. "$ROOT/scripts/lib-manifest.sh"
. "$ROOT/scripts/lib-build-invariance-batch.sh"
. "$ROOT/scripts/lib-linux-memory-limit.sh"
BOUNDED_POOL_LABEL=shared-object
. "$ROOT/scripts/lib-bounded-pool.sh"

SHARED_OBJECT_WORKERS=${TYPELISP_SHARED_OBJECT_WORKERS:-4}
case "$SHARED_OBJECT_WORKERS" in
    1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16) ;;
    *)
        echo "invalid TYPELISP_SHARED_OBJECT_WORKERS: $SHARED_OBJECT_WORKERS (expected 1-16)" >&2
        exit 2
        ;;
esac
SHARED_OBJECT_COMPILE_WORKERS=${TYPELISP_SHARED_OBJECT_COMPILE_WORKERS:-4}
case "$SHARED_OBJECT_COMPILE_WORKERS" in
    1 | 2 | 3 | 4) ;;
    *)
        echo "invalid TYPELISP_SHARED_OBJECT_COMPILE_WORKERS: $SHARED_OBJECT_COMPILE_WORKERS (expected 1-4)" >&2
        exit 2
        ;;
esac

# Each slot compiles and then checks its batch. Limit both phases to the
# smaller worker setting and admit their maximum concurrent caps together.
SHARED_OBJECT_POOL_WORKERS=$SHARED_OBJECT_COMPILE_WORKERS
if [ "$SHARED_OBJECT_WORKERS" -lt "$SHARED_OBJECT_POOL_WORKERS" ]; then
    SHARED_OBJECT_POOL_WORKERS=$SHARED_OBJECT_WORKERS
fi
SHARED_OBJECT_POOL_MIB=5632
SHARED_OBJECT_HEAVY_MIB=1536
SHARED_OBJECT_MEDIUM_MIB=1280
SHARED_OBJECT_LIGHT_MIB=384

WORKDIR="$ROOT/target/shared-object-code-model"
COMPILE_CHUNKS_DIR="$WORKDIR/compile-chunks"
COMPILE_QUEUE="$WORKDIR/compile.queue"
PROBES="$WORKDIR/admission"
thread_diagnostic='error[E0723]: backend: raw TypeLisp thread creation is unsupported in the shared-object code model; use host-created threads'

expect_thread_diagnostic() {
    _output=$1
    shift
    if TYPELISP_BACKEND_CODE_MODEL=shared-object "$COMPILER" compile "$@" \
        --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
        > "$_output.stdout" 2> "$_output.stderr"; then
        fail "expected shared-object thread rejection for $*"
    fi
    grep -Fxq "$thread_diagnostic" "$_output.stderr" || {
        cat "$_output.stderr" >&2
        fail "missing thread diagnostic for $*"
    }
    [ ! -e "$_output" ] && [ ! -e "$_output.fixups" ] || fail "published rejected output $_output"
}

chunk_fail() {
    printf '%s: %s\n' "$2" "$3" >> "$1"
}

check_batch() {
    _job=$1
    _chunk_failures="$COMPILE_CHUNKS_DIR/$_job.failures"
    : > "$_chunk_failures"
    while IFS='|' read -r _source _assembly; do
        dir=${_assembly%/*}
        name=${dir##*/}
        if ! "$COMPILER" assemble "$dir/$name.s" -o "$dir/$name.o" 2> "$dir/assemble.stderr"; then
            chunk_fail "$_chunk_failures" "$name" "assembly failed: $(head -1 "$dir/assemble.stderr")"
            continue
        fi
        if readelf -rW "$dir/$name.o" | grep -q 'R_X86_64_TPOFF32'; then
            chunk_fail "$_chunk_failures" "$name" "object has a local-exec TLS relocation"
        fi
        if ! cc -shared -o "$dir/cc.so" "$dir/$name.o" 2> "$dir/cc.stderr"; then
            chunk_fail "$_chunk_failures" "$name" "cc -shared failed: $(grep -v ': warning:' "$dir/cc.stderr" | head -1)"
            continue
        fi
        if ! ld -shared -o "$dir/ld.so" "$dir/$name.o" 2> "$dir/ld.stderr"; then
            chunk_fail "$_chunk_failures" "$name" "ld -shared failed: $(head -1 "$dir/ld.stderr")"
            continue
        fi
        readelf -d --dyn-syms -W "$dir/cc.so" "$dir/ld.so" | awk -v name="$name" -v fail_file="$_chunk_failures" '
            function check_current() {
                if (so == "") return
                if (has_textrel) {
                    printf "%s: %s DSO has text relocations\n", name, so >> fail_file
                }
                if (!has_static_tls) {
                    printf "%s: %s DSO lacks DF_STATIC_TLS\n", name, so >> fail_file
                }
                if (exported != "") {
                    printf "%s: %s DSO exports %s \n", name, so, exported >> fail_file
                }
            }
            /^File: / {
                check_current()
                files++
                so = ($0 ~ /\/cc\.so$/) ? "cc" : "ld"
                sec = ""
                has_textrel = 0
                has_static_tls = 0
                exp_count = 0
                exported = ""
                next
            }
            /^Dynamic section at / { sec = "dyn"; next }
            /^Symbol table '\''\.dynsym'\''/ { sec = "dynsym"; next }
            /^Symbol table / { sec = ""; next }
            sec == "dyn" {
                if ($0 ~ /TEXTREL/) has_textrel = 1
                if ($0 ~ /STATIC_TLS/) has_static_tls = 1
                next
            }
            sec == "dynsym" && /^[[:space:]]*[0-9]+:/ && $7 != "UND" {
                if (exp_count < 3) {
                    exported = (exported == "" ? $8 : exported " " $8)
                    exp_count++
                }
            }
            END {
                check_current()
                if (files != 2) {
                    printf "%s: readelf inspected %d of 2 DSOs\n", name, files + 0 >> fail_file
                }
            }
        '
        rm -f "$dir/$name.s" "$dir/$name.o" "$dir/cc.so" "$dir/ld.so"
    done < "$COMPILE_CHUNKS_DIR/$_job.txt"
    return 0
}

run_shared_object_job() {
    _job=$1
    case "$_job" in
        batch-*)
            TYPELISP_BACKEND_CODE_MODEL=shared-object "$COMPILER" compile \
                --batch "$COMPILE_CHUNKS_DIR/$_job.txt" \
                --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
                > "$COMPILE_CHUNKS_DIR/$_job.stdout" 2> "$COMPILE_CHUNKS_DIR/$_job.stderr" || return "$?"
            check_batch "$_job"
            ;;
        reject-*)
            while IFS='|' read -r _rname _rsrc; do
                _rout="$PROBES/$_rname.s"
                expect_thread_diagnostic "$_rout" "$ROOT/$_rsrc" -o "$_rout"
            done < "$COMPILE_CHUNKS_DIR/$_job.names"
            ;;
        probe-diag-*)
            while IFS='|' read -r _pout _psrc _plevel _pmode; do
                [ -n "$_pout" ] || continue
                if [ -n "$_pmode" ]; then
                    expect_thread_diagnostic "$_pout" "$_psrc" "$_pmode" --opt-level "$_plevel" -o "$_pout"
                else
                    expect_thread_diagnostic "$_pout" "$_psrc" --opt-level "$_plevel" -o "$_pout"
                fi
            done < "$COMPILE_CHUNKS_DIR/$_job.spec"
            ;;
        probe-allow-*)
            while IFS='|' read -r _pout _psrc _plevel; do
                [ -n "$_pout" ] || continue
                TYPELISP_BACKEND_CODE_MODEL=shared-object "$COMPILER" compile "$_psrc" \
                    --stdlib-root "$ROOT/stdlib" --opt-level "$_plevel" -o "$_pout"
                cc -c "$_pout" -o "$_pout.o"
                if readelf -rW "$_pout.o" | awk '$5 == "tl_thread_init" { found = 1 } END { exit !found }'; then
                    fail "unexpected raw thread relocation in $_pout.o"
                fi
            done < "$COMPILE_CHUNKS_DIR/$_job.spec"
            ;;
        probe-batch)
            for _order in before after; do
                _bout="$PROBES/batch-$_order.s"
                _good="$ROOT/tests/shared-object/thread-unused.tl|$_bout.good"
                _bad="$ROOT/tests/shared-object/thread-init-stored.tl|$_bout"
                if [ "$_order" = before ]; then
                    printf '%s\n' "$_good" "$_bad" > "$_bout.batch"
                else
                    printf '%s\n' "$_bad" "$_good" > "$_bout.batch"
                fi
                expect_thread_diagnostic "$_bout" --batch "$_bout.batch"
                if [ "$_order" = before ]; then
                    [ -s "$_bout.good" ] || fail "missing successful batch output before rejection"
                else
                    [ ! -e "$_bout.good" ] || fail "unexpected output after batch rejection"
                fi
            done
            ;;
        *)
            fail "unknown shared-object compile pool job: $_job"
            ;;
    esac
}

# The pool relaunches just one job inside its kernel-enforced reservation.
# Keep the worker path above the workdir setup so it never restages the corpus.
if [ "${1:-}" = --pool-job ]; then
    run_shared_object_job "$2"
    exit
fi

bounded_pool_run_job() {
    TYPELISP_BIN="$COMPILER" linux_memory_limit_run "$(($2 * 1048576))" \
        timeout --signal=TERM --kill-after=5s 900 "$ROOT/scripts/verify-linux-shared-object-code-model.sh" --pool-job "$1"
}

for tool in cc ld readelf; do
    if ! command -v "$tool" > /dev/null 2>&1; then
        echo "shared-object code model gate needs $tool" >&2
        exit 1
    fi
done

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR/cases" "$WORKDIR/generated" "$COMPILE_CHUNKS_DIR" "$PROBES"

# Generate wide_struct_literal_decls.tl inside WORKDIR so this gate has no
# ordering dependency on stage2-native-integration-corpus and never mutates the
# repository working tree.
GENERATED_WIDE_DECLS="$WORKDIR/generated/wide_struct_literal_decls.tl"
awk -f "$ROOT/tests/integration/wide_struct_literal_decls.awk" > "$GENERATED_WIDE_DECLS"

# The integration runner records copies in a plan; this gate copies at once.
stage_plan_copy() {
    mkdir -p "$(dirname -- "$2")"
    cp "$1" "$2"
}

COMBINED_MANIFEST="$WORKDIR/manifest.combined"
manifest_concat_dir "$ROOT/tests/integration/manifest.d" > "$COMBINED_MANIFEST"
NORMALIZED="$WORKDIR/manifest.normalized"
awk -v host=linux -f "$ROOT/scripts/expand-integration-manifest.awk" \
    "$COMBINED_MANIFEST" > "$NORMALIZED"

EXPECTED_RAW_THREADS="$ROOT/tests/shared-object/raw-thread-cases.expected"
REJECTED="$WORKDIR/rejected.txt"
ACCEPTED="$WORKDIR/accepted.txt"
: > "$REJECTED"
: > "$ACCEPTED"
awk -F '|' -v rejected="$REJECTED" -v accepted="$ACCEPTED" '
    FILENAME == ARGV[1] { raw[$1] = 1; next }
    !$1 || /^#/ || $7 ~ /^opt-level:/ { next }
    $1 in raw { print $1 "|" $2 > rejected; next }
    { print > accepted }
' "$EXPECTED_RAW_THREADS" "$NORMALIZED"
cut -d '|' -f 1 "$REJECTED" | LC_ALL=C sort > "$REJECTED.sorted"
cmp "$EXPECTED_RAW_THREADS" "$REJECTED.sorted" || fail "stale shared-object thread expectation"

BATCH="$WORKDIR/batch.txt"
NAMES="$WORKDIR/names.txt"
: > "$BATCH"
: > "$NAMES"
while IFS='|' read -r name source _want _stdout _args deps extra _suite || [ -n "$name" ]; do
    stage=0
    case "${extra:-}" in
        stage-stdlib | stage-stdlib+*) stage=1 ;;
    esac
    case_dir="$WORKDIR/cases/$name"
    stage_plan_copy "$ROOT/$source" "$case_dir/$name.tl"
    case "$deps" in
        "" | -) ;;
        *)
            for dep in $deps; do
                if [ "$dep" = "wide_struct_literal_decls.tl" ]; then
                    stage_plan_copy "$GENERATED_WIDE_DECLS" "$case_dir/$dep"
                else
                    copy_dep "$dep" "$(dirname -- "$ROOT/$source")" "$case_dir" "$stage"
                fi
            done
            ;;
    esac
    printf '%s|%s\n' "$case_dir/$name.tl" "$case_dir/$name.s" >> "$BATCH"
    printf '%s\n' "$name" >> "$NAMES"
done < "$ACCEPTED"

echo "[shared-object] compile $(wc -l < "$NAMES" | tr -d ' ') programs, $(wc -l < "$REJECTED" | tr -d ' ') rejections, and admission probes with the shared-object code model"
: > "$COMPILE_QUEUE"

# Use transitive compiler LOC for src/ smokes, with a base cost and staged
# source LOC for other tests. Spread the heaviest rows across batches first
# and queue the batches by total estimated work.
SRC_WEIGHTS="$WORKDIR/src-weights.txt"
build_invariance_write_src_weights "$ACCEPTED" "$SRC_WEIGHTS" "$ROOT"
paste -d '|' "$ACCEPTED" "$BATCH" | awk -F '|' -v weights="$SRC_WEIGHTS" '
    BEGIN {
        while ((getline < weights) > 0) loc[$1] = $2
        close(weights)
    }
    {
        source = $(NF-1)
        if ($2 in loc && loc[$2] > 0) {
            cost = loc[$2]
        } else {
            cost = 2000
            while ((getline line < source) > 0) cost += 4
            close(source)
        }
        print cost "|" source "|" $NF
    }
' | LC_ALL=C sort -t '|' -k1,1nr > "$WORKDIR/weighted-batch.txt"

awk -F '|' -v dir="$COMPILE_CHUNKS_DIR" -v heavy="$SHARED_OBJECT_HEAVY_MIB" \
    -v medium="$SHARED_OBJECT_MEDIUM_MIB" -v light="$SHARED_OBJECT_LIGHT_MIB" '
    BEGIN { buckets = 32 }
    {
        bucket = 1
        for (i = 2; i <= buckets; i++) {
            if (weight[i] < weight[bucket]) bucket = i
        }
        job = sprintf("batch-%03d", bucket)
        print $2 "|" $3 >> (dir "/" job ".txt")
        close(dir "/" job ".txt")
        weight[bucket] += $1
        if ($1 > max_row[bucket]) max_row[bucket] = $1
    }
    END {
        for (i = 1; i <= buckets; i++) {
            if (weight[i] > 0) {
                cap = (max_row[i] >= 700000 ? heavy : (max_row[i] >= 100000 ? medium : light))
                print weight[i] "|" sprintf("batch-%03d", i) "|" cap
            }
        }
    }
' "$WORKDIR/weighted-batch.txt" | LC_ALL=C sort -t '|' -k1,1nr | cut -d '|' -f 2- >> "$COMPILE_QUEUE"

LC_ALL=C sort "$BATCH" > "$WORKDIR/batch.expected"
cat "$COMPILE_CHUNKS_DIR"/batch-*.txt | LC_ALL=C sort > "$WORKDIR/batch.planned"
cmp "$WORKDIR/batch.expected" "$WORKDIR/batch.planned" || fail "shared-object compile plan changed case coverage"

# Queue the pinned raw-thread rejections in small chunks.
awk -v size=4 -v dir="$COMPILE_CHUNKS_DIR" -v queue="$COMPILE_QUEUE" -v cap="$SHARED_OBJECT_LIGHT_MIB" '
    {
        job = sprintf("reject-%02d", int((NR - 1) / size) + 1)
        if (job != last) {
            if (last != "") close(dir "/" last ".names")
            print job "|" cap >> queue
            last = job
        }
        print > (dir "/" job ".names")
    }
' "$REJECTED"

# Exercise CLI routes and reference forms that the linked corpus cannot cover.
PROBE_DIAG_SPECS="$WORKDIR/probe-diag.specs"
THREAD_RUNTIME_SOURCE=$(awk -F '|' '$1 == "thread_runtime" { print $2 }' "$REJECTED")
THREAD_SAFE_I64_SOURCE=$(awk -F '|' '$1 == "thread_safe_i64" { print $2 }' "$REJECTED")
[ -n "$THREAD_RUNTIME_SOURCE" ] && [ -n "$THREAD_SAFE_I64_SOURCE" ] || fail "missing raw-thread probe sources"
: > "$PROBE_DIAG_SPECS"
for level in 0 1 2; do
    for source in \
        tests/shared-object/thread-init-tail.tl \
        tests/shared-object/thread-init-stored.tl \
        tests/shared-object/thread-init-data.tl \
        "$ROOT/$THREAD_RUNTIME_SOURCE" \
        "$ROOT/$THREAD_SAFE_I64_SOURCE"; do
        out="$PROBES/$(basename "$source" .tl)-$level.s"
        printf '%s|%s|%s|\n' "$out" "$source" "$level" >> "$PROBE_DIAG_SPECS"
    done
    for mode in no-entry pic; do
        out="$PROBES/library-$mode-$level.s"
        printf '%s|%s|%s|--%s\n' "$out" "$ROOT/tests/shared-object/thread-init-library.tl" "$level" "$mode" >> "$PROBE_DIAG_SPECS"
    done
    _allow_job="probe-allow-$level"
    printf '%s|%s|%s\n' "$PROBES/thread-unused-$level.s" "tests/shared-object/thread-unused.tl" "$level" > "$COMPILE_CHUNKS_DIR/$_allow_job.spec"
    printf '%s|%s|%s\n' "$PROBES/thread-shadow-$level.s" "tests/shared-object/thread-shadow.tl" "$level" >> "$COMPILE_CHUNKS_DIR/$_allow_job.spec"
    printf '%s|%s\n' "$_allow_job" "$SHARED_OBJECT_LIGHT_MIB" >> "$COMPILE_QUEUE"
done
awk -v size=4 -v dir="$COMPILE_CHUNKS_DIR" -v queue="$COMPILE_QUEUE" -v cap="$SHARED_OBJECT_LIGHT_MIB" '
    {
        job = sprintf("probe-diag-%02d", int((NR - 1) / size) + 1)
        if (job != last) {
            if (last != "") close(dir "/" last ".spec")
            print job "|" cap >> queue
            last = job
        }
        print > (dir "/" job ".spec")
    }
' "$PROBE_DIAG_SPECS"
printf 'probe-batch|%s\n' "$SHARED_OBJECT_LIGHT_MIB" >> "$COMPILE_QUEUE"

COMPILE_POOL_DIR="$WORKDIR/compile-pool"
bounded_pool_init "$COMPILE_POOL_DIR" "$SHARED_OBJECT_POOL_MIB" "$COMPILE_QUEUE" || exit 1
bounded_pool_start "$COMPILE_POOL_DIR" "$SHARED_OBJECT_POOL_WORKERS"
compile_status=0
bounded_pool_join "$COMPILE_POOL_DIR" || compile_status=$?
: > "$WORKDIR/compile.stdout"
: > "$WORKDIR/compile.stderr"
for chunk_out in "$COMPILE_CHUNKS_DIR"/batch-*.stdout; do
    [ -f "$chunk_out" ] || continue
    cat "$chunk_out" >> "$WORKDIR/compile.stdout"
done
for chunk_err in "$COMPILE_CHUNKS_DIR"/batch-*.stderr; do
    [ -f "$chunk_err" ] || continue
    cat "$chunk_err" >> "$WORKDIR/compile.stderr"
done
if [ "$compile_status" -ne 0 ]; then
    echo "shared-object compile/check pool failed" >&2
    sed 's/^/  /' "$WORKDIR/compile.stderr" | head -40 >&2
    exit 1
fi
echo "[shared-object] $(wc -l < "$REJECTED" | tr -d ' ') programs rejected for reachable raw thread creation"

FAILURES="$WORKDIR/failures.txt"
: > "$FAILURES"

for chunk_fail_file in "$COMPILE_CHUNKS_DIR"/batch-*.failures; do
    [ -f "$chunk_fail_file" ] || continue
    cat "$chunk_fail_file" >> "$FAILURES"
done

if [ -s "$FAILURES" ]; then
    echo "shared-object code model failures:" >&2
    sed 's/^/  /' "$FAILURES" >&2
    exit 1
fi
echo "[shared-object] $(wc -l < "$NAMES" | tr -d ' ') programs link as DSOs with no text relocation, local-exec TLS or export"

DL="$WORKDIR/dlopen"
mkdir -p "$DL"
if ! TYPELISP_BACKEND_CODE_MODEL=shared-object "$COMPILER" compile \
    "$ROOT/tests/shared-object/worker.tl" -o "$DL/worker.s" \
    --stdlib-root "$ROOT/stdlib" > "$DL/compile.stdout" 2> "$DL/compile.stderr"; then
    echo "shared-object worker compile failed" >&2
    sed 's/^/  /' "$DL/compile.stderr" >&2
    exit 1
fi
# The C halves of the test are written here: TypeLisp is the implementation
# language, and C fixtures live in scripts (scripts/check-implementation-languages.sh).
cat > "$DL/shim.c" <<'SHIM_C'
/* shim.c - the export of the shared-object dlopen test (#8257). Every TypeLisp symbol in the DSO is hidden, so this shim, linked
 * into the same DSO, is its one default-visibility entry. It runs the
 * program's global initializers once, then calls the TypeLisp function.
 * #8194's export and lifecycle children replace this with the real contract. */
#include <pthread.h>

extern void tl_shared_object_init(void);
extern long _tl_worker_work(long seed);

static pthread_once_t typelisp_once = PTHREAD_ONCE_INIT;

static void typelisp_init(void) { tl_shared_object_init(); }

__attribute__((visibility("default"))) long typelisp_test_work(long seed) {
    pthread_once(&typelisp_once, typelisp_init);
    return _tl_worker_work(seed);
}
SHIM_C
cat > "$DL/driver.c" <<'DRIVER_C'
/* driver.c - host of the shared-object dlopen test (#8257). It loads the DSO
 * built from worker.tl and shim.c, then calls the
 * test export from two threads at once, repeatedly. Each thread allocates
 * through its own TypeLisp arena in the TLS block the dynamic loader gave the
 * DSO. Every result must match the value computed here; exits 0 when all do. */
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>

typedef long (*work_fn)(long);

static work_fn work;

static long digits(long value) {
    long count = 1;
    while (value >= 10) {
        value /= 10;
        count++;
    }
    return count;
}

static long expected(long seed) {
    long total = 0;
    for (long i = 0; i < 2000; i++) {
        total += digits(seed + i) + 4;
    }
    return total;
}

static void *run(void *arg) {
    long seed = (long)arg;
    long want = expected(seed);
    for (int round = 0; round < 50; round++) {
        if (work(seed) != want) {
            return (void *)1;
        }
    }
    return (void *)0;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: driver LIBRARY\n");
        return 2;
    }
    void *library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (library == NULL) {
        fprintf(stderr, "dlopen: %s\n", dlerror());
        return 1;
    }
    work = (work_fn)dlsym(library, "typelisp_test_work");
    if (work == NULL) {
        fprintf(stderr, "dlsym: %s\n", dlerror());
        return 1;
    }
    pthread_t threads[2];
    for (long t = 0; t < 2; t++) {
        if (pthread_create(&threads[t], NULL, run, (void *)(995 + t * 9000)) != 0) {
            return 1;
        }
    }
    int failed = 0;
    for (int t = 0; t < 2; t++) {
        void *result;
        pthread_join(threads[t], &result);
        failed |= result != (void *)0;
    }
    if (failed) {
        fprintf(stderr, "shared-object worker returned a wrong result\n");
        return 1;
    }
    printf("ok\n");
    return 0;
}
DRIVER_C
"$COMPILER" assemble "$DL/worker.s" -o "$DL/worker.o"
cc -fPIC -c "$DL/shim.c" -o "$DL/shim.o"
cc -shared -o "$DL/libworker.so" "$DL/worker.o" "$DL/shim.o" -lpthread
cc "$DL/driver.c" -o "$DL/driver" -ldl -lpthread
exported=$(readelf --dyn-syms -W "$DL/libworker.so" | awk 'NR > 3 && $7 != "UND" { print $8 }')
if [ "$exported" != "typelisp_test_work" ]; then
    echo "shared-object worker DSO must export only typelisp_test_work, exports: $exported" >&2
    exit 1
fi
if ! "$DL/driver" "$DL/libworker.so" > "$DL/driver.stdout" 2> "$DL/driver.stderr"; then
    echo "shared-object dlopen test failed" >&2
    sed 's/^/  /' "$DL/driver.stderr" >&2
    exit 1
fi
echo "[shared-object] dlopen test: two threads allocate through the DSO's arenas"

# A --backtrace shared object must assemble and link at every optimization
# level, with and without --cfg compile-profile (#8975): the code model splits
# the backtrace table into relocation-carrying rows and read-only path strings,
# so every declaration of the map section needs the writable flags. A read-only
# one makes GNU as reject the changed section attributes and would need a text
# relocation. A fatal fault inside such a DSO must also abort with its own
# source location and a symbolized frame.
FAULT="$WORKDIR/backtrace-fault"
mkdir -p "$FAULT"
# The C halves of the test are written here for the same reason as the dlopen
# test above: TypeLisp is the implementation language and C fixtures live in
# scripts.
cat > "$FAULT/shim.c" <<'SHIM_C'
/* shim.c - the export of the shared-object backtrace regression (#8975). It
 * hands the runtime this thread's stack bounds, runs the program's global
 * initializers once, then calls the TypeLisp function that divides by the
 * driver's zero. */
#define _GNU_SOURCE
#include <pthread.h>
#include <stddef.h>

extern void tl_shared_object_init(void);
extern void tl_backtrace_stack_set(void *, void *);
extern long _tl_backtrace_fault_fault(long divisor);

long typelisp_test_fault(long divisor) {
    pthread_attr_t attr;
    void *stack;
    size_t size;
    if (pthread_getattr_np(pthread_self(), &attr) != 0) return 7;
    int result = pthread_attr_getstack(&attr, &stack, &size);
    pthread_attr_destroy(&attr);
    if (result != 0) return 8;
    tl_shared_object_init();
    tl_backtrace_stack_set(stack, (char *)stack + size);
    return _tl_backtrace_fault_fault(divisor);
}
SHIM_C
cat > "$FAULT/driver.c" <<'DRIVER_C'
/* driver.c - host of the shared-object backtrace regression (#8975). It loads
 * the DSO built from backtrace_fault.tl and shim.c and calls the export with a
 * zero divisor. The TypeLisp division check must abort with the legacy
 * division status and a symbolized frame instead of returning. */
#include <dlfcn.h>
#include <stdio.h>

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: driver LIBRARY\n");
        return 2;
    }
    void *library = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (library == NULL) {
        fprintf(stderr, "dlopen: %s\n", dlerror());
        return 1;
    }
    long (*fault)(long) = (long (*)(long))dlsym(library, "typelisp_test_fault");
    if (fault == NULL) {
        fprintf(stderr, "dlsym: %s\n", dlerror());
        return 1;
    }
    fault(0);
    fprintf(stderr, "shared-object fault returned instead of aborting\n");
    return 1;
}
DRIVER_C
cc -fPIC -c "$FAULT/shim.c" -o "$FAULT/shim.o"
cc "$FAULT/driver.c" -o "$FAULT/driver" -ldl
for level in 0 1 2; do
    for profiled in no yes; do
        profile_flags=''
        suffix=''
        if [ "$profiled" = yes ]; then
            profile_flags='--cfg compile-profile'
            suffix='-profile'
        fi
        fault_case="$FAULT/backtrace_fault-$level$suffix"
        if ! TYPELISP_BACKEND_CODE_MODEL=shared-object "$COMPILER" compile \
            "$ROOT/tests/shared-object/backtrace_fault.tl" --backtrace \
            --opt-level "$level" $profile_flags -o "$fault_case.s" \
            --stdlib-root "$ROOT/stdlib" \
            > "$fault_case.compile.stdout" 2> "$fault_case.compile.stderr"; then
            echo "shared-object backtrace fixture compile failed at $level$suffix" >&2
            sed 's/^/  /' "$fault_case.compile.stderr" >&2
            exit 1
        fi
        # Every switch to the backtrace table carries the writable relocation
        # flags, and the symbolized strings stay in their own read-only section.
        awk '
            /[[:space:]]\.(push)?section/ && /typelisp_backtrace/ {
                if ($2 != ".data.rel.ro.typelisp_backtrace,\"aw\",@progbits") bad = 1
                count++
            }
            END { if (count < 1 || bad) exit 1 }
        ' "$fault_case.s" || \
            fail "shared-object backtrace fixture has a read-only backtrace map section at $level$suffix"
        grep -q '^[[:space:]]*\.section tl_backtrace_string_data,"a",@progbits$' "$fault_case.s" || \
            fail "shared-object backtrace fixture has no read-only backtrace string section at $level$suffix"
        "$COMPILER" assemble "$fault_case.s" -o "$fault_case.o"
        # -z text rejects the relocated backtrace table if it lands in a
        # read-only section; -z defs keeps the DSO's runtime wholly inside
        # itself.
        cc -shared -Wl,-z,text,-z,defs -o "$fault_case.so" "$fault_case.o"
        # The linked table bounds must be writable data enclosing the emitted
        # rows, and the paths the rows name read-only data.
        nm -P -t d "$fault_case.so" | awk '
            $1 == "__start_tl_backtrace_map_data" { begin = $3; if ($2 != "d") bad = 1 }
            $1 == "__stop_tl_backtrace_map_data" { end = $3 }
            $1 == "__start_tl_backtrace_string_data" { strings_begin = $3; if ($2 != "r") bad = 1 }
            $1 == "__stop_tl_backtrace_string_data" { strings_end = $3 }
            END {
                exit !(begin != "" && end != "" && (begin + 0) < (end + 0) && strings_begin != "" &&
                    strings_end != "" && (strings_begin + 0) < (strings_end + 0) && !bad)
            }
        ' || fail "shared-object backtrace DSO has unwritable table bounds or writable path strings at $level$suffix"
        # --opt-level 2 inlines `fault` into `main`, so only the levels that keep
        # the export below run it through the shim.
        if [ "$level" != 2 ]; then
            cc -shared -Wl,-z,text,-z,defs -o "$fault_case.fault.so" \
                "$fault_case.o" "$FAULT/shim.o" -lpthread
            result=0
            "$FAULT/driver" "$fault_case.fault.so" \
                > "$fault_case.fault.stdout" 2> "$fault_case.fault.stderr" || result=$?
            [ "$result" -eq 135 ] || \
                fail "shared-object arithmetic fault exited $result at $level$suffix, expected 135"
            [ ! -s "$fault_case.fault.stdout" ] || \
                fail "shared-object arithmetic fault wrote to stdout at $level$suffix"
            grep -Fx 'stack backtrace:' "$fault_case.fault.stderr" > /dev/null || \
                fail "shared-object arithmetic fault printed no backtrace at $level$suffix"
            grep -F "tl: $ROOT/tests/shared-object/backtrace_fault.tl:7:6: integer division or remainder error: dividend=42 divisor=0" \
                "$fault_case.fault.stderr" > /dev/null || \
                fail "shared-object arithmetic fault lost its source location at $level$suffix"
            grep -F "backtrace_fault.tl::fault at $ROOT/tests/shared-object/backtrace_fault.tl:7:3" \
                "$fault_case.fault.stderr" > /dev/null || \
                fail "shared-object arithmetic fault lost its symbolized frame at $level$suffix"
        fi
    done
done
echo "[shared-object] dlopen arithmetic fault: source-located division abort with a symbolized frame"

# One function's rows name two paths in the DSO's single row section: a
# helper.tl row sits between two main.tl rows, and each reports its own path.
PATHS="$WORKDIR/abort-row-paths"
PATHS_SRC="$ROOT/tests/integration/abort_row_paths"
mkdir -p "$PATHS"
cat > "$PATHS/shim.c" <<'SHIM_C'
#include <stdlib.h>
extern void tl_shared_object_init(void);
extern long _tl_main_mixed(long a, long b, long c);
long typelisp_test_fault(long zero) {
    long which = atol(getenv("ABORT_ROW_CASE"));
    tl_shared_object_init();
    return _tl_main_mixed(which != 0, which != 1, which != 2) + zero;
}
SHIM_C
TYPELISP_BACKEND_CODE_MODEL=shared-object "$COMPILER" compile "$PATHS_SRC/main.tl" \
    --opt-level 0 -o "$PATHS/main.s" --stdlib-root "$ROOT/stdlib" > "$PATHS/compile.out" 2>&1 || \
    fail "shared-object two-path abort fixture compile failed"
"$COMPILER" assemble "$PATHS/main.s" -o "$PATHS/main.o"
cc -shared -fPIC -o "$PATHS/main.so" "$PATHS/main.o" "$PATHS/shim.c" -lpthread
while read -r which site; do
    result=0
    ABORT_ROW_CASE=$which "$FAULT/driver" "$PATHS/main.so" 2> "$PATHS/stderr" || result=$?
    [ "$result" -eq 135 ] && grep -F "tl: $PATHS_SRC/$site" "$PATHS/stderr" > /dev/null || \
        fail "shared-object abort row $which exited $result or lost its path: $(head -1 "$PATHS/stderr")"
done <<'ROWS'
0 main.tl:9:6: integer division or remainder error: dividend=70 divisor=0
1 helper.tl:4:4: integer division or remainder error: dividend=91 divisor=0
2 main.tl:9:42: integer division or remainder error: dividend=72 divisor=0
ROWS
echo "[shared-object] two-path abort rows: each row of one function reports its own path"

# A --no-entry library object is sectioned: each literal unit gets its own
# quoted `.rodata.<label>` section, whose relocated descriptors must still move
# out of read-only data.
LIB="$WORKDIR/library"
mkdir -p "$LIB"
if ! TYPELISP_BACKEND_CODE_MODEL=shared-object "$COMPILER" compile \
    "$ROOT/tests/shared-object/library.tl" --no-entry -o "$LIB/library.s" \
    --stdlib-root "$ROOT/stdlib" > "$LIB/compile.stdout" 2> "$LIB/compile.stderr"; then
    echo "shared-object library compile failed" >&2
    sed 's/^/  /' "$LIB/compile.stderr" >&2
    exit 1
fi
if ! grep -q '^\.section "\.rodata\.' "$LIB/library.s"; then
    echo "shared-object library object has no sectioned literal" >&2
    exit 1
fi
"$COMPILER" assemble "$LIB/library.s" -o "$LIB/library.o"
ld -shared -o "$LIB/library.so" "$LIB/library.o"
case "$(readelf -d "$LIB/library.so")" in
    *TEXTREL*)
        echo "shared-object library DSO has text relocations" >&2
        exit 1
        ;;
esac
echo "[shared-object] --no-entry library DSO has no text relocation"
