#!/usr/bin/env sh
set -eu

# ci-verify.sh - the repository's CI verification gate.
#
# Runs the gates of scripts/ci-gates.d/*.tsv in Kahn topological order
# (priority desc, id asc). Fetches the published
# stage0 artifact when TYPELISP_BIN is unset. The seed performs the single
# compiler build of the flow: the stage1->stage2->stage3 bootstrap fixpoint over
# src/main.tl, with a stage4 fallback when needed. Every remaining gate then
# runs on the converged compiler (the branch-built full CLI).
#
# --gates runs a dependency-closed subset of the same table: the named gates
# plus every gate their needs reach, in table order. A subset is a partial
# result, never a verification success.
#
# --jobs N runs up to N gates at once: a gate starts once every gate it needs
# passed and while the memory reservations of the running gates fit
# --memory-mib. One job, the default, runs the table in order.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-ci-gates.sh"
GATES_DIR="$ROOT/scripts/ci-gates.d"
HOST_TOOLS_FILE="$ROOT/scripts/ci-host-tools.tsv"
TAB=$(printf '\t')

usage() {
    cat >&2 <<'EOF'
usage: scripts/ci-verify.sh [--gates ID[,ID...]] [--jobs N --memory-mib MIB]
       scripts/ci-verify.sh --list-gates linux|windows [--gates ID[,ID...]]

Runs the repository's CI verification gate: every gate of scripts/ci-gates.d/*.tsv
that applies to this host, in scheduled topological order.
If TYPELISP_BIN is unset, downloads stage0 with scripts/fetch-stage0.sh.
PR merge checkouts pin it to the first parent; other runs default to stage0-latest.
TYPELISP_BIN is the seed compiler and performs the single compiler build of
the flow: the bootstrap stage1->stage2->stage3 fixpoint over src/main.tl, with
a stage4 fallback when needed. Every remaining gate runs on the converged
bootstrapped compiler.

--gates runs only the named host gates plus the closure of their needs, in
table order. Unless that closure is the whole host inventory the result is
partial: no verification-complete timing row and no success message.

--jobs N (1-16, default 1) runs up to N gates at once. A gate starts once every
gate it needs passed and while the memory column of the running gates, plus
its own, fits --memory-mib, which --jobs above 1 requires. Each gate's output is
printed whole when it finishes. Every gate still runs, and the first failure
stops further starts.

Before the first gate starts, every host tool that scripts/ci-host-tools.tsv
lists for a selected gate must be usable; a missing one fails the run at once
with its install hint.

--list-gates prints the host inventory, or with --gates the dependency-closed
selection, without running CI.
EOF
}

# Agent/contributor note: do not make CI pass by skipping gates when a PR needs
# a new compiler/runtime capability. Split that work instead: first land the
# compiler/runtime support, then land a follow-up PR that uses the new feature.
# A short green run caused by skipped gates is a CI bug, not a successful check.
#
# NO-RETRY POLICY: the verify-* gates run each `typelisp` invocation
# exactly once. A crash (segfault / Windows access violation / illegal
# instruction) is a real compiler/runtime bug, NOT transient infra flake — fix
# the bug. Do NOT re-introduce a retry loop or a `VERIFY_*_ATTEMPTS`-style knob
# to retry crashing invocations: that only hides the bug behind a green run.
# (The release-republish retry in fetch-stage0.sh is unrelated — it rides out a
# genuinely transient mutable-asset race, not a compiler crash.)

# ci_gates_plan HOST [ID,...]
#   Validate the whole table, then print the HOST rows (id, hosts, label,
#   needs projected onto HOST, compiler, memory, locks, command), or only the
#   requested gates plus the closure of their needs, in scheduled order.
ci_gates_plan() {
    ci_gates_plan_dir "$GATES_DIR" "$1" "${2:-}"
}

# Every command must name something that exists: the scripts/ files it runs
# and the gate_* functions defined in this file.
ci_gates_check_commands() {
    _ci_command_rows=$(ci_gates_load "$GATES_DIR") || return 1
    ci_gates_check_loaded_commands "$_ci_command_rows"
}

ci_gates_check_loaded_commands() {
    _ci_missing=0
    for _ci_word in $(printf '%s\n' "$1" | awk -F '\t' '{ print $9 }' |
        tr -d '\r"' | tr ' ' '\n' |
        grep -E '^(gate_[a-z0-9_]+|scripts/[A-Za-z0-9._/-]+)$' | sort -u); do
        case "$_ci_word" in
            gate_*) command -v "$_ci_word" >/dev/null 2>&1 ;;
            *) [ -f "$ROOT/$_ci_word" ] ;;
        esac || {
            echo "ci-gates.d: command names a missing script or gate function: $_ci_word" >&2
            _ci_missing=1
        }
    done
    return "$_ci_missing"
}

ci_verify_error() {
    echo "[ci-verify] ERROR: $*" >&2
}

# ci_host_tools_plan HOST [ID,...] [VALIDATED_ROWS]
#   Validate the whole host-tool table against the gate table, then print the
#   HOST rows of the selected gates: tool, the selected gates that run it, check
#   and install.
ci_host_tools_plan() {
    if [ "$#" -ge 3 ]; then
        _ci_ht_gates=$3
    else
        _ci_ht_gates=$(ci_gates_load "$GATES_DIR") || return 1
    fi
    awk -F '\t' -v host="$1" -v selection=",${2:-}," '
        function fail(message) {
            print "ci-host-tools.tsv: " message > "/dev/stderr"
            invalid = 1
            exit 1
        }
        { sub(/\r$/, "") }
        # ci_gates_load has validated the gate table; only its hosts are read.
        FNR == NR {
            gate_hosts[$1] = $3
            next
        }
        /^#/ { next }
        !header {
            if ($0 != "tool\thosts\tgates\tcheck\tinstall")
                fail("line " FNR ": expected the tool/hosts/gates/check/install header")
            header = 1
            next
        }
        {
            if (NF != 5 || $1 == "" || $3 == "" || $4 == "" || $5 == "")
                fail("line " FNR ": expected five nonempty fields")
            if ($2 != "all" && $2 != "linux" && $2 != "windows") fail("line " FNR ": invalid hosts: " $2)
            count = split($3, list, ",")
            selected = ""
            for (n = 1; n <= count; n++) {
                id = list[n]
                if (id == "") fail("line " FNR ": empty gate ID in: " $3)
                if (!(id in gate_hosts)) fail("line " FNR ": unknown gate: " id)
                if (row_gates[id]++) fail("line " FNR ": duplicate gate: " id)
                if (gate_hosts[id] != "all" && gate_hosts[id] != $2)
                    fail("line " FNR ": " id " does not run on every host of the row (" gate_hosts[id] ")")
                if (($2 == "all" || $2 == host) && index(selection, "," id ","))
                    selected = (selected == "" ? id : selected ", " id)
            }
            delete row_gates
            if (selected != "") print $1 "\t" selected "\t" $4 "\t" $5
        }
        END {
            if (invalid) exit 1
            if (!header) fail("missing the tool/hosts/gates/check/install header")
        }
    ' - "$HOST_TOOLS_FILE" <<EOF
$_ci_ht_gates
EOF
}

# ci_host_gnu_time BIN
#   BIN is GNU time: it reports a resident-set peak through -f %M, which the
#   TLCI native-route RSS guard reads, and through -v, which the docs-site one
#   reads.
ci_host_gnu_time() {
    [ -x "$1" ] || return 1
    _ci_peak_kb=$("$1" -f '%M' true 2>&1 >/dev/null) || return 1
    case "$_ci_peak_kb" in
        "" | *[!0-9]*) return 1 ;;
    esac
    "$1" -v -o /dev/null true >/dev/null 2>&1
}

# ci_host_tools_require HOST ID,...
#   Before any gate starts, fail when this host lacks a tool that a selected
#   gate runs, listing every missing tool with its gates and install hint.
ci_host_tools_require() {
    _ci_tools=$(ci_host_tools_plan "$1" "$2") || exit 1
    _ci_tools_missing=0
    while IFS=$TAB read -r _ci_tool _ci_tool_gates _ci_tool_check _ci_tool_install; do
        [ -n "$_ci_tool" ] || continue
        if (eval "$_ci_tool_check") >/dev/null 2>&1; then
            continue
        fi
        if [ "$_ci_tools_missing" -eq 0 ]; then
            echo >&2
            ci_verify_error "this host lacks tools that selected gates run; install them rather than skipping those gates:"
        fi
        _ci_tools_missing=1
        echo "[ci-verify]   $_ci_tool, for $_ci_tool_gates" >&2
        echo "[ci-verify]     $_ci_tool_install" >&2
    done <<EOF
$_ci_tools
EOF
    if [ "$_ci_tools_missing" -ne 0 ]; then
        ci_verify_error "no gate started; CONTRIBUTING.md lists the host prerequisites"
        exit 1
    fi
}

required_gate_unavailable() {
    gate=$1
    shift
    echo >&2
    ci_verify_error "CI must run every required gate; skipped gates hide compiler regressions."
    ci_verify_error "unable to run required gate: $gate"
    for detail in "$@"; do
        echo "[ci-verify]   $detail" >&2
    done
    exit 1
}

ensure_executable() {
    label=$1
    compiler=$2
    if [ ! -f "$compiler" ]; then
        echo "$label compiler does not exist: $compiler" >&2
        exit 1
    fi
    if [ ! -x "$compiler" ]; then
        chmod +x "$compiler" 2>/dev/null || true
    fi
    if [ ! -x "$compiler" ]; then
        echo "$label compiler is not executable: $compiler" >&2
        exit 1
    fi
}

# Read the one path a producer gate wrote to PATH_FILE into CI_VERIFY_HANDOFF.
read_handoff() {
    if [ ! -s "$2" ]; then
        ci_verify_error "$1 did not write its handoff path: $2"
        return 1
    fi
    read -r CI_VERIFY_HANDOFF < "$2" || true
}

# Producer gates hand their artifacts to later gates through these path files,
# because gates may run in different pool workers.
CI_VERIFY_STAGE1_PATH_FILE="$ROOT/target/ci-verify-stage1.path"
CI_VERIFY_STAGE2_PATH_FILE="$ROOT/target/ci-verify-stage2.path"
CI_VERIFY_OPT2_REFERENCE_PATH_FILE="$ROOT/target/ci-verify-opt2-reference.path"
CI_VERIFY_PROFILE_PATH_FILE="$ROOT/target/ci-verify-compile-profile-cli.path"

# ci_verify_load_handoffs NEEDS
#   Set the produced compilers and artifact paths a gate may use. A gate
#   receives an artifact only from a producer among its needs, which passed in
#   this run before the gate started; every other one names a path that cannot
#   exist, so a gate that uses an artifact without needing its producer fails
#   whatever order the gates ran in.
ci_verify_load_handoffs() {
    STAGE1_BIN="$CI_VERIFY_UNPRODUCED/previous-stage-compiler"
    STAGE2_BIN="$CI_VERIFY_UNPRODUCED/converged-compiler"
    COMPILE_PROFILE_BIN="$CI_VERIFY_UNPRODUCED/compile-profile-compiler"
    OPT2_REFERENCE_ASM="$CI_VERIFY_UNPRODUCED/build-invariance-opt1-reference.s"
    case ",$1," in
        *,bootstrap-compiler,*)
            read_handoff "bootstrap previous-stage compiler capture" "$CI_VERIFY_STAGE1_PATH_FILE" || return 1
            STAGE1_BIN=$CI_VERIFY_HANDOFF
            ensure_executable "previous-stage" "$STAGE1_BIN"
            read_handoff "bootstrap fixpoint compiler capture" "$CI_VERIFY_STAGE2_PATH_FILE" || return 1
            STAGE2_BIN=$CI_VERIFY_HANDOFF
            ensure_executable "bootstrapped compiler" "$STAGE2_BIN"
            ;;
    esac
    case ",$1," in
        *,stage2-opt1-opt2-build-invariance,*)
            read_handoff "build-invariance opt1 reference handoff" "$CI_VERIFY_OPT2_REFERENCE_PATH_FILE" || return 1
            OPT2_REFERENCE_ASM=$CI_VERIFY_HANDOFF
            if [ ! -s "$OPT2_REFERENCE_ASM" ]; then
                ci_verify_error "build-invariance published a missing or empty assembly: $OPT2_REFERENCE_ASM"
                return 1
            fi
            ;;
    esac
    case ",$1," in
        *,stage2-compile-profile-verifier,*)
            read_handoff "compile-profile verifier" "$CI_VERIFY_PROFILE_PATH_FILE" || return 1
            COMPILE_PROFILE_BIN=$CI_VERIFY_HANDOFF
            ensure_executable "compile-profile" "$COMPILE_PROFILE_BIN"
            ;;
    esac
}

# Gates whose setup or handoff does not fit one command line. A gate runs with
# errexit off, so each step checks its own status.

# The single compiler build of the flow: the seed bootstraps src/main.tl through
# successive stages at opt2 until the compiler's own code converges (normally
# stage2 == stage3, with a stage3 == stage4 fallback). Every later gate needs
# this gate and runs on the resulting converged compiler - the branch-built full
# CLI, handed over via the compatibility-named stage2 path file - so the artifact
# under test is the one the bootstrap just produced. Do not add per-gate
# compiler rebuilds. The fixpoint compare is the whole compiler handoff: nothing
# this gate leaves behind changes those bytes, so bootstrap-fixpoint proves the
# embedded-provenance parity beside the downstream gates instead of in front of
# them.
#
# A local scripts/ci-affected.sh --run may name a content-addressed cache entry
# (scripts/lib-ci-local.sh): a valid one restores this gate's outputs instead of
# rebuilding them; otherwise the gate records them there once it passes.
#
# A hosted CI lane checks for its sibling lane's slim bootstrap set of this
# run attempt (scripts/lib-ci-bootstrap-transport.sh), polling with a
# deadlock-free total order when the sibling is in_progress. A present set
# must match its producer's digest and be reproduced on this runner against
# its sealed producer digests; a set that fails either fails the gate. The set
# carries the stdlib sysroot the producer's bootstrap built, so a consumer
# builds none. Without one, the lane bootstraps and packs its own set for the
# sibling. The gate always leaves the transport receipt and "ready" or "none",
# which the workflow's upload step waits for.
gate_bootstrap_compiler() {
    rm -rf "$CI_BOOTSTRAP_TRANSPORT_DIR"
    mkdir -p "$CI_BOOTSTRAP_TRANSPORT_DIR" || return 1
    (gate_bootstrap_compiler_run)
    _gbc_status=$?
    [ -e "$CI_BOOTSTRAP_TRANSPORT_DIR/ready" ] || : > "$CI_BOOTSTRAP_TRANSPORT_DIR/none"
    return $_gbc_status
}

gate_bootstrap_compiler_run() {
    ci_bootstrap_transport_receipt built - - || return 1
    _gbc_built=0
    if ci_local_cache_valid "$CI_LOCAL_CACHE_ENTRY"; then
        ci_local_cache_restore "$CI_LOCAL_CACHE_ENTRY" "$ROOT" "$CI_LOCAL_BOOTSTRAP_WORKDIR" \
            "$CI_VERIFY_STAGE1_PATH_FILE" "$CI_VERIFY_STAGE2_PATH_FILE" || return 1
        ci_verify_load_handoffs bootstrap-compiler || return 1
        echo "[ci-verify] local cache hit: reused the proven bootstrap and stdlib sysroot: $STAGE2_BIN"
    elif ci_bootstrap_transport_enabled &&
        ci_bootstrap_transport_fetch "$CI_BOOTSTRAP_TRANSPORT_DIR/import"; then
        _gbc_set=$(ci_bootstrap_transport_unpack "$ROOT" "$CI_BOOTSTRAP_TRANSPORT_DIR/import" \
            "$CI_BOOTSTRAP_TRANSPORT_DIR/unpacked") || return 1
        ci_bootstrap_transport_restore "$CI_BOOTSTRAP_TRANSPORT_DIR/unpacked/set" "$ROOT" "$CI_LOCAL_BOOTSTRAP_WORKDIR" \
            "$CI_VERIFY_STAGE1_PATH_FILE" "$CI_VERIFY_STAGE2_PATH_FILE" || return 1
        rm -rf "$CI_BOOTSTRAP_TRANSPORT_DIR/import" "$CI_BOOTSTRAP_TRANSPORT_DIR/unpacked"
        TYPELISP_BOOTSTRAP_PHASE=transported \
            TYPELISP_CI_BOOTSTRAP_ENVELOPE_DIR=$CI_COMPILER_ENVELOPE_DIR \
            scripts/check-bootstrap-fixpoint.sh "$SEED_TYPELISP_BIN" || return $?
        ci_bootstrap_transport_receipt transported "$(ci_bootstrap_transport_sibling "$TYPELISP_CI_LANE")" "$_gbc_set" || return 1
        ci_verify_load_handoffs bootstrap-compiler || return 1
        echo "[ci-verify] every gate runs the sibling's converged compiler, reproduced on this runner: $STAGE2_BIN"
    else
        _gbc_built=1
        # The bootstrap also builds the prebuilt stdlib sysroot beside the
        # converged handed-off compiler, overlapped with stage2 -> stage3.s, so
        # downstream CI gates see it without affecting the fixpoint.
        sysroot_target=linux-x86_64
        [ "$HOST_OS" != windows ] || sysroot_target=windows-x86_64
        TYPELISP_BOOTSTRAP_PHASE=compiler \
            TYPELISP_BOOTSTRAP_STAGE1_PATH_FILE=$CI_VERIFY_STAGE1_PATH_FILE \
            TYPELISP_BOOTSTRAP_STAGE2_PATH_FILE=$CI_VERIFY_STAGE2_PATH_FILE \
            TYPELISP_BOOTSTRAP_SYSROOT_TARGET=$sysroot_target \
            TYPELISP_BOOTSTRAP_SYSROOT_JOBS=$CI_VERIFY_JOBS \
            TYPELISP_CI_BOOTSTRAP_ENVELOPE_DIR=$CI_COMPILER_ENVELOPE_DIR \
            scripts/check-bootstrap-fixpoint.sh "$SEED_TYPELISP_BIN" || return $?
        # The cross-mode differential also runs the previous-stage compiler.
        ci_verify_load_handoffs bootstrap-compiler || return 1
        echo "[ci-verify] every gate runs the converged bootstrapped compiler: $STAGE2_BIN"
    fi

    # Fail-closed run-capability probe: stage2 must compile -> assemble -> link ->
    # RUN a native program before the run-assert tiers may execute. A failed
    # probe is a CI failure, never a reason to omit gates.
    if [ "$HOST_OS" = linux ]; then
        if ! stage2_safety_corpus_supported "$STAGE2_BIN"; then
            required_gate_unavailable "Linux stage2 compile->assemble->ld->run probe" \
                "safety, integration, examples, SPMD, and stdlib run-assert tiers depend on this probe"
        fi
        echo "[ci-verify] stage2 compile->assemble->ld->run capability confirmed"
    else
        if ! stage2_can_compile_native_windows "$STAGE2_BIN"; then
            required_gate_unavailable "Windows stage2 compile->assemble->lld-link->run probe" \
                "safety, integration, and examples run-assert tiers depend on this probe"
        fi
        echo "[ci-verify] stage2 compile->assemble->lld-link->run capability confirmed"
    fi
    if [ "$_gbc_built" = 1 ] && ci_bootstrap_transport_enabled; then
        ci_bootstrap_transport_export "$(dirname -- "$STAGE2_BIN")" "$STAGE2_BIN"
    fi
    if [ -n "$CI_LOCAL_CACHE_ENTRY" ] && ! ci_local_cache_valid "$CI_LOCAL_CACHE_ENTRY"; then
        ci_local_cache_store "$CI_LOCAL_CACHE_ENTRY" "$ROOT" "$(dirname -- "$STAGE2_BIN")" "$STAGE2_BIN" || return 1
    fi
}

# Publish the converged compiler role. The first lane of each host runs the
# embedded compile. Its sibling publishes its own fixpoint and disk receipt
# for the host aggregate to match against that parity proof.
gate_bootstrap_fixpoint() {
    if ci_local_cache_valid "$CI_LOCAL_CACHE_ENTRY" && [ -f "$CI_LOCAL_CACHE_ENTRY/fixpoint.ok" ]; then
        echo "[ci-verify] local cache hit: embedded-provenance parity already passed for $CI_LOCAL_CACHE_ENTRY"
        return 0
    fi
    parity_mode=full
    if [ "${TYPELISP_CI_COMPILER_ENVELOPES:-0}" = 1 ]; then
        parity_mode=$(ci_bootstrap_parity_mode github "$TYPELISP_CI_LANE")
    fi
    if [ "$parity_mode" = full ]; then
        TYPELISP_BOOTSTRAP_PHASE=parity \
            scripts/check-bootstrap-fixpoint.sh "$SEED_TYPELISP_BIN" || return $?
        if ci_local_cache_valid "$CI_LOCAL_CACHE_ENTRY"; then
            : > "$CI_LOCAL_CACHE_ENTRY/fixpoint.ok"
        fi
    else
        echo "[ci-verify] embedded parity requires the matching host lane receipt"
    fi
    ci_verify_load_handoffs bootstrap-compiler || return 1
    if [ -n "$CI_COMPILER_ENVELOPE_DIR" ]; then
        ci_timing_run bootstrap-converged artifact-snapshot \
            scripts/ci-compiler-artifact.sh publish "$ROOT" "$CI_COMPILER_ENVELOPE_DIR" \
            "$HOST_OS" bootstrap-converged "$STAGE2_BIN" "$SEED_TYPELISP_BIN" "$STAGE1_BIN" || return $?
    fi
}

stage2_safety_corpus_supported() {
    compiler=$1
    probe_dir="$ROOT/target/ci-verify-safety-probe"
    rm -rf "$probe_dir"
    mkdir -p "$probe_dir"
    asm="$probe_dir/division_by_zero_trap.s"
    obj="$probe_dir/division_by_zero_trap.o"
    bin="$probe_dir/division_by_zero_trap"

    if ! "$compiler" compile "$ROOT/tests/safety/division_by_zero_trap.tl" \
        --target linux-x86_64 \
        --stdlib-root "$ROOT/stdlib" \
        -o "$asm" \
        > "$probe_dir/compile.stdout" 2> "$probe_dir/compile.stderr"; then
        echo "[ci-verify] stage2 safety probe compile failed"
        sed 's/^/  /' "$probe_dir/compile.stdout" >&2 || true
        sed 's/^/  /' "$probe_dir/compile.stderr" >&2 || true
        return 1
    fi
    if ! "$compiler" assemble "$asm" -o "$obj" > "$probe_dir/assemble.stdout" 2> "$probe_dir/assemble.stderr"; then
        echo "[ci-verify] stage2 safety probe assemble failed"
        sed 's/^/  /' "$probe_dir/assemble.stdout" >&2 || true
        sed 's/^/  /' "$probe_dir/assemble.stderr" >&2 || true
        return 1
    fi
    entry=$(linux_entry_symbol_for_asm "$asm") || exit $?
    # A pristine --stdlib-root compiles against the prebuilt stdlib beside the
    # compiler, whose runtime lives in the sysroot archive.
    probe_archive=$(linux_stdlib_archive_for_asm "$asm" "${compiler:-}")
    if ! ld "$obj" ${probe_archive:+-z noexecstack --gc-sections -z start-stop-gc --start-group "$probe_archive" --end-group} \
        -o "$bin" -static -e "$entry" \
        > "$probe_dir/link.stdout" 2> "$probe_dir/link.stderr"; then
        echo "[ci-verify] stage2 safety probe link failed"
        sed 's/^/  /' "$probe_dir/link.stdout" >&2 || true
        sed 's/^/  /' "$probe_dir/link.stderr" >&2 || true
        return 1
    fi

    "$bin" > "$probe_dir/run.stdout" 2> "$probe_dir/run.stderr"
    probe_status=$?
    if [ "$probe_status" -ne 135 ]; then
        echo "[ci-verify] stage2 safety probe expected guarded div-zero exit 135, got $probe_status"
        sed 's/^/  /' "$probe_dir/run.stdout" >&2 || true
        sed 's/^/  /' "$probe_dir/run.stderr" >&2 || true
        return 1
    fi
    if ! grep -F \
        "integer division or remainder error: dividend=1 divisor=0" \
        "$probe_dir/run.stderr" >/dev/null; then
        echo "[ci-verify] stage2 safety probe missing guarded div-zero stderr" >&2
        sed 's/^/  /' "$probe_dir/run.stdout" >&2 || true
        sed 's/^/  /' "$probe_dir/run.stderr" >&2 || true
        return 1
    fi
    return 0
}

# Windows analog of stage2_safety_corpus_supported: can the bootstrapped Windows
# stage2 compile -> assemble -> lld-link -> RUN a native program? Uses a normal
# exit-42 fixture (not a trap: bare hardware traps surface as Windows structured
# exceptions whose shell exit code is unstable under MSYS/Git Bash).
stage2_can_compile_native_windows() {
    compiler=$1
    probe_dir="$ROOT/target/ci-verify-win-probe"
    rm -rf "$probe_dir"
    mkdir -p "$probe_dir"
    asm="$probe_dir/probe.s"
    obj="$probe_dir/probe.obj"
    bin="$probe_dir/probe.exe"
    if ! "$compiler" compile "$ROOT/tests/safety/integer_wrap_cast_defined.tl" \
        --target windows-x86_64 --stdlib-root "$ROOT/stdlib" -o "$asm" \
        > "$probe_dir/compile.out" 2>&1; then
        echo "[ci-verify] windows stage2 compile-native probe compile failed"
        sed 's/^/  /' "$probe_dir/compile.out" >&2 || true
        return 1
    fi
    if ! "$compiler" assemble "$asm" -o "$obj" --target windows-x86_64 \
        > "$probe_dir/asm.out" 2>&1; then
        echo "[ci-verify] windows stage2 compile-native probe assemble failed"
        sed 's/^/  /' "$probe_dir/asm.out" >&2 || true
        return 1
    fi
    # A pristine --stdlib-root compiles against the prebuilt stdlib beside the
    # compiler, whose runtime lives in the sysroot archive.
    probe_archive=$(windows_stdlib_archive_for_asm "$asm" "${compiler:-}")
    # The driver's default manifest.
    . "$ROOT/scripts/lib-pe-resources.sh"
    pe_manifest_res "$probe_dir" || return 1
    probe_manifest=$(cygpath -aw "$probe_dir/manifest.res")
    if [ -n "$probe_archive" ]; then
        if ! lld-link -NOLOGO "$(cygpath -aw "$obj")" "$probe_manifest" "$(cygpath -aw "$probe_archive")" -OPT:REF \
            "-OUT:$(cygpath -aw "$bin")" \
            -SUBSYSTEM:CONSOLE -ENTRY:_tl_start -NODEFAULTLIB kernel32.lib ntdll.lib \
            > "$probe_dir/link.out" 2>&1; then
            echo "[ci-verify] windows stage2 compile-native probe link failed"
            sed 's/^/  /' "$probe_dir/link.out" >&2 || true
            return 1
        fi
    elif ! lld-link -NOLOGO "$(cygpath -aw "$obj")" "$probe_manifest" "-OUT:$(cygpath -aw "$bin")" \
        -SUBSYSTEM:CONSOLE -ENTRY:_tl_start -NODEFAULTLIB kernel32.lib ntdll.lib \
        > "$probe_dir/link.out" 2>&1; then
        echo "[ci-verify] windows stage2 compile-native probe link failed"
        sed 's/^/  /' "$probe_dir/link.out" >&2 || true
        return 1
    fi
    "$bin" < /dev/null > "$probe_dir/run.out" 2>&1
    probe_status=$?
    if [ "$probe_status" -ne 42 ]; then
        echo "[ci-verify] windows stage2 compile-native probe expected exit 42, got $probe_status"
        return 1
    fi
    return 0
}

# The Linux opt2 gate compares against the validated build-invariance output.
# Windows compiles its own reference.
gate_build_invariance() {
    TYPELISP_BUILD_INVARIANCE_OPT1_REFERENCE_PATH_FILE=$CI_VERIFY_OPT2_REFERENCE_PATH_FILE \
        TYPELISP_CI_REFERENCE_ENVELOPE_DIR=$CI_REFERENCE_ENVELOPE_DIR \
        scripts/check-build-invariance.sh
}

gate_opt2_cli_regression() {
    if [ "$HOST_OS" = windows ]; then
        scripts/check-opt2-cli-regression.sh
        return $?
    fi
    echo "[ci-verify] opt2 gate reuses build-invariance reference: $OPT2_REFERENCE_ASM"
    TYPELISP_OPT2_CLI_REFERENCE_ASM=$OPT2_REFERENCE_ASM scripts/check-opt2-cli-regression.sh
}

# The compile-profile verifier reuses the embedded stdlib image the image gate
# built and publishes its profile-enabled CLI, which the TLCI stress and
# package gates run instead of paying for another full self-compile.
gate_compile_profile() {
    TYPELISP_COMPILE_PROFILE_CLI_PATH_FILE=$CI_VERIFY_PROFILE_PATH_FILE \
        TYPELISP_COMPILE_PROFILE_EMBEDDED_TLCI_REUSE=1 \
        scripts/verify-compile-profile.sh || return $?
    ci_verify_load_handoffs stage2-compile-profile-verifier
}

# On Linux the benchmark suites run the cases perf/benchmarks/*.tsv
# assigns them; Windows runs every case.
gate_benchmark_correctness() {
    if [ "$HOST_OS" = windows ]; then
        scripts/bench.sh --correctness
        return $?
    fi
    _ci_cases=$(benchmark_ci_case_csv "$ROOT" benchmark) || return $?
    scripts/bench.sh --correctness --cases "$_ci_cases"
}

gate_optimization_opt2_correctness() {
    if [ "$HOST_OS" = windows ]; then
        scripts/run-optimization-benchmarks.sh --correctness --tl-opt-level 2
        return $?
    fi
    _ci_cases=$(benchmark_ci_case_csv "$ROOT" optimization-opt2) || return $?
    scripts/run-optimization-benchmarks.sh --correctness --tl-opt-level 2 \
        --cases "$_ci_cases"
}

# check-instruction-counts.sh reports and skips without valgrind outside GitHub
# Actions; required CI must not, so ci-host-tools.tsv makes valgrind a host tool
# of the instruction-count gates, required before any gate starts, and both
# scripts fail in Actions without it. The hosted lanes run this gate and
# self_compile in separate checkouts. Full-host verification still needs the
# instruction-count lock because both preserve their measured paths under
# target/instruction-count-check.
gate_instruction_counts() {
    _ir_jobs=${TYPELISP_IR_CHECK_JOBS:-2}
    TYPELISP_IR_CHECK_COMPILER=$STAGE2_BIN scripts/check-instruction-counts.sh \
        --suite instruction-main \
        --cached-base-only \
        --jobs "$_ir_jobs" \
        --output target/instruction-count-check
}

# self_compile has no checked row: this gate records the measurement and its
# identity for the PR's comparison against main's reference (perf/README.md).
gate_self_compile_measurement() {
    scripts/self-compile.sh measure --compiler "$STAGE2_BIN"
}

gate_self_compile_check() {
    if [ -n "${TYPELISP_SELF_COMPILE_PR_NUMBER:-}" ] && [ -n "${GH_TOKEN:-}" ]; then
        scripts/self-compile.sh check --cached-base-only
    fi
}

gate_heavy_instruction_counts() {
    _ir_jobs=${TYPELISP_IR_CHECK_JOBS:-2}
    TYPELISP_IR_CHECK_COMPILER=$STAGE2_BIN scripts/check-instruction-counts.sh \
        --suite instruction-heavy \
        --cached-base-only \
        --runs 1 \
        --jobs "$_ir_jobs" \
        --output target/instruction-count-heavy
}

# Hosts without native AVX-512 already ran every AVX-512 program of the SPMD,
# gang-width, package-call and cross-mode gates under the pinned Intel SDE. A
# native AVX-512 host repeats each suite with SDE forced in its own gate, after
# that suite's ordinary gates (its needs) consumed the native observations it
# overwrites. The forced policy moves only AVX-512 executions, so those gates
# select only AVX-512 modes (TYPELISP_SIMD_MODE_FILTER): the non-AVX-512 work
# would compile and execute exactly as the ordinary gates did. The forced SPMD
# run writes target/spmd-simd-verify-sde with its AVX-512 observations, reads
# the ordinary root's native scalar reference, and the forced cross-mode run
# reads native observations from that same ordinary root, so neither disturbs
# the native observations the ordinary cross-mode gate consumes.
# ci_sde_fallback_run holds the one route decision and forced environment; as in
# those harnesses, CI=true requires every route and local runs report an
# unavailable one.
ci_sde_fallback_run() {
    _ci_sde_tag=$1
    _ci_sde_report=$2
    _ci_sde_command=$3
    _ci_sde_required=0
    case "${CI:-false}" in true | 1) _ci_sde_required=1 ;; esac
    _ci_sde_isas=$(sh scripts/detect-simd-isa.sh) || {
        ci_verify_error "SIMD ISA detection failed, so the SDE fallback route is unknown"
        return 1
    }
    _ci_sde_isas=$(printf '%s\n' "$_ci_sde_isas" | tr -d '\r' | tr '\n' ' ')
    case " $_ci_sde_isas" in
        *' avx512 '*)
            if [ -z "${TYPELISP_SDE_BIN:-}" ] && [ "$_ci_sde_required" = 0 ]; then
                echo "[$_ci_sde_tag] unavailable locally: native AVX-512 host without TYPELISP_SDE_BIN (scripts/fetch-sde.sh); CI=true runs the forced-SDE suite"
                return 0
            fi
            env TYPELISP_AVX512_EXECUTION=sde TYPELISP_CROSS_MODE_PREVIOUS_COMPILER="$STAGE1_BIN" \
                TYPELISP_SIMD_MODE_FILTER=avx512 \
                TYPELISP_SPMD_SIMD_WORKDIR="$ROOT/target/spmd-simd-verify-sde" \
                TYPELISP_SPMD_SIMD_ARTIFACT_ROOT="$ROOT/target/spmd-simd-verify-sde" \
                TYPELISP_SPMD_SIMD_NATIVE_ROOT="$ROOT/target/spmd-simd-verify" \
                scripts/run-memory-bounded.sh --limit-mib 8192 \
                --report "$_ci_sde_report" -- bash -e -c "$_ci_sde_command"
            return $?
            ;;
    esac
    # Not applicable only when the ordinary gates' route for AVX-512 is SDE.
    if (. "$ROOT/scripts/lib-simd-execution.sh" && simd_execution_init &&
        simd_execution_mode avx512 && [ "$SIMDEX_MODE" = sde ]); then
        echo "[$_ci_sde_tag] not applicable: no native AVX-512 (native ISAs: ${_ci_sde_isas:-none}); every ordinary AVX-512 execution used Intel SDE 10.13.1"
        return 0
    fi
    if [ "$_ci_sde_required" = 1 ]; then
        ci_verify_error "no native AVX-512 and no Intel SDE route: the ordinary AVX-512 executions did not use SDE"
        return 1
    fi
    echo "[$_ci_sde_tag] unavailable locally: neither native AVX-512 nor TYPELISP_SDE_BIN; the ordinary gates reported their AVX-512 executions skipped"
}

# The forced cross-mode differential validates the forced SPMD gate's SDE
# receipts, so it needs that gate as well as the ordinary cross-mode gate.
gate_sde_fallback_spmd_simd() {
    ci_sde_fallback_run sde-fallback-spmd-simd target/sde-fallback-spmd-simd.memory \
        'scripts/verify-spmd-simd.sh'
}

gate_sde_fallback_gang_width() {
    ci_sde_fallback_run sde-fallback-gang-width target/sde-fallback-gang-width.memory \
        'scripts/verify-codegen-cases.sh tests/spmd/gang-width.cases'
}

gate_sde_fallback_package_calls() {
    ci_sde_fallback_run sde-fallback-package-calls target/sde-fallback-package-calls.memory \
        'scripts/verify-spmd-package-calls.sh'
}

gate_sde_fallback_cross_mode_differential() {
    ci_sde_fallback_run sde-fallback-cross-mode-differential target/sde-fallback-cross-mode-differential.memory \
        'scripts/verify-cross-mode-differential.sh'
}

# Arguments and listing are read-only and must be handled before any runtime
# initialization.
CI_VERIFY_GATES=
CI_VERIFY_JOBS=1
CI_VERIFY_MEMORY_MIB=
case "${1:-}" in
    -h | --help)
        usage
        exit 0
        ;;
    --list-gates)
        if { [ "$#" -ne 2 ] && { [ "$#" -ne 4 ] || [ "$3" != --gates ]; }; } ||
            { [ "$2" != linux ] && [ "$2" != windows ]; }; then
            usage
            exit 2
        fi
        # Validate the whole table before printing anything.
        gate_rows=$(ci_gates_load "$GATES_DIR")
        ci_gates_check_loaded_commands "$gate_rows"
        CI_VERIFY_PLAN=$(ci_gates_plan_loaded "$2" "${4:-}" "$gate_rows")
        ci_host_tools_plan "$2" "" "$gate_rows" > /dev/null
        printf 'id\thosts\tlabel\tneeds\tmemory\tlocks\n'
        printf '%s\n' "$CI_VERIFY_PLAN" | cut -f 1-4,6,7
        exit 0
        ;;
esac
while [ "$#" -gt 0 ]; do
    case "$1" in
        --gates | --jobs | --memory-mib)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then
                usage
                exit 2
            fi
            case "$1" in
                --gates) CI_VERIFY_GATES=$2 ;;
                --jobs) CI_VERIFY_JOBS=$2 ;;
                --memory-mib) CI_VERIFY_MEMORY_MIB=$2 ;;
            esac
            shift 2
            ;;
        *)
            usage
            exit 2
            ;;
    esac
done
case "$CI_VERIFY_JOBS" in
    [1-9] | 1[0-6]) ;;
    *)
        echo "--jobs must be an integer from 1 to 16: $CI_VERIFY_JOBS" >&2
        exit 2
        ;;
esac
case "$CI_VERIFY_MEMORY_MIB" in
    "") ;;
    *[!0-9]* | 0*)
        echo "--memory-mib must be a positive MiB count: $CI_VERIFY_MEMORY_MIB" >&2
        exit 2
        ;;
esac
if [ "$CI_VERIFY_JOBS" -gt 1 ] && [ -z "$CI_VERIFY_MEMORY_MIB" ]; then
    echo "--jobs $CI_VERIFY_JOBS needs --memory-mib: the memory the running gates may reserve at once" >&2
    exit 2
fi

# Local-only acceleration that only scripts/ci-affected.sh --run requests;
# hosted CI fails closed if it ever sees it.
. "$ROOT/scripts/lib-ci-local.sh"
ci_local_require_not_hosted
. "$ROOT/scripts/lib-ci-bootstrap-transport.sh"

. "$ROOT/scripts/lib-linux-entry.sh"
. "$ROOT/scripts/lib-ci-timing.sh"
. "$ROOT/scripts/lib-benchmark.sh"
BOUNDED_POOL_LABEL=ci-verify
. "$ROOT/scripts/lib-bounded-pool.sh"

HOST_OS=linux
case "$(uname -s)" in
    Linux*) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *)
        echo "CI verification is unsupported on this host: $(uname -s)" >&2
        exit 1
        ;;
esac

ci_gates_check_commands
CI_VERIFY_INVENTORY=$(ci_gates_plan "$HOST_OS")
CI_VERIFY_PLAN=$(ci_gates_plan "$HOST_OS" "$CI_VERIFY_GATES")
CI_VERIFY_HOST_COUNT=$(printf '%s\n' "$CI_VERIFY_INVENTORY" | awk 'END { print NR }')
CI_VERIFY_SELECTED_COUNT=$(printf '%s\n' "$CI_VERIFY_PLAN" | awk 'END { print NR }')
CI_VERIFY_COMPLETE=0
if [ "$CI_VERIFY_SELECTED_COUNT" = "$CI_VERIFY_HOST_COUNT" ]; then
    CI_VERIFY_COMPLETE=1
fi
if [ -n "$CI_VERIFY_GATES" ]; then
    if [ "$CI_VERIFY_COMPLETE" != 1 ]; then
        echo "[ci-verify] partial run: $CI_VERIFY_SELECTED_COUNT of $CI_VERIFY_HOST_COUNT $HOST_OS gates"
        printf '%s\n' "$CI_VERIFY_PLAN" | awk -F '\t' -v request=",$CI_VERIFY_GATES," '
            {print "[ci-verify]   " (index(request, "," $1 ",") ? "requested " : "needed    ") $1}'
    else
        echo "[ci-verify] --gates $CI_VERIFY_GATES closes over the complete $HOST_OS inventory"
    fi
fi
CI_VERIFY_PLAN_IDS=$(printf '%s\n' "$CI_VERIFY_PLAN" | cut -f 1 | tr '\n' ',')
ci_host_tools_require "$HOST_OS" "$CI_VERIFY_PLAN_IDS"

if [ "${TYPELISP_CI_TIMING:-0}" = 1 ]; then
    ci_timing_init "$ROOT/target/ci-timing/$HOST_OS.tsv" "$HOST_OS"
    ci_timing_set_now_ms
    CI_VERIFY_STARTED_MS=$CI_TIMING_NOW_MS
    trap 'ci_timing_summary "$TYPELISP_CI_TIMING_FILE" 10' EXIT
fi

# Only the two bootstraps consume the seed; a selection without them needs none.
SEED_TYPELISP_BIN=
case ",$CI_VERIFY_PLAN_IDS" in
    *,bootstrap-compiler,* | *,tlci-mutation-bootstrap-fixpoint,*)
        if [ -z "${TYPELISP_BIN:-}" ]; then
            if [ "${GITHUB_EVENT_NAME:-}" = pull_request ] &&
                git rev-parse --verify 'HEAD^2' >/dev/null 2>&1 &&
                ! git rev-parse --verify 'HEAD^3' >/dev/null 2>&1 &&
                stage0_base=$(git rev-parse --verify 'HEAD^1' 2>/dev/null); then
                scripts/fetch-stage0.sh --at-commit "$stage0_base"
            else
                scripts/fetch-stage0.sh
            fi
            SEED_TYPELISP_BIN="$ROOT/target/stage0/typelisp"
            if [ "$HOST_OS" = windows ]; then
                SEED_TYPELISP_BIN="$SEED_TYPELISP_BIN.exe"
            fi
        else
            SEED_TYPELISP_BIN=$TYPELISP_BIN
        fi
        ensure_executable "seed" "$SEED_TYPELISP_BIN"
        ;;
esac

# The local bootstrap cache entry keyed on the sources and this seed, if any.
CI_LOCAL_CACHE_ENTRY=
CI_LOCAL_BOOTSTRAP_WORKDIR="$ROOT/target/bootstrap-fixpoint"
case ",$CI_VERIFY_PLAN_IDS" in
    *,bootstrap-compiler,*)
        if [ -n "${TYPELISP_CI_LOCAL_CACHE:-}" ]; then
            if [ "${TYPELISP_CI_COMPILER_ENVELOPES:-0}" != 0 ] || [ -n "${TYPELISP_BOOTSTRAP_WORKDIR:-}" ]; then
                ci_verify_error "the local bootstrap cache records neither compiler envelopes nor a custom bootstrap workdir"
                exit 2
            fi
            CI_LOCAL_CACHE_ENTRY="$TYPELISP_CI_LOCAL_CACHE/$(ci_local_cache_key "$ROOT" "$SEED_TYPELISP_BIN")" || exit 1
            if ci_local_cache_valid "$CI_LOCAL_CACHE_ENTRY"; then
                if ci_local_cache_needs_provenance "$CI_VERIFY_PLAN_IDS" &&
                    ! ci_local_cache_matches_provenance "$CI_LOCAL_CACHE_ENTRY" "$ROOT"; then
                    echo "[ci-verify] local bootstrap cache bypassed: planned provenance gate disagrees with cached HEAD/HEAD^{tree}: $CI_LOCAL_CACHE_ENTRY"
                    CI_LOCAL_CACHE_ENTRY=
                else
                    echo "[ci-verify] local bootstrap cache hit: $CI_LOCAL_CACHE_ENTRY"
                fi
            else
                echo "[ci-verify] local bootstrap cache miss; the bootstrap will record: $CI_LOCAL_CACHE_ENTRY"
            fi
        fi
        ;;
esac

# The plan (and, from the envelope, a CI lane's receipt) names exactly these gates.
mkdir -p "$ROOT/target"
CI_VERIFY_PLAN_FILE="$ROOT/target/ci-verify-plan.tsv"
CI_VERIFY_RESULTS_FILE="$ROOT/target/ci-verify-results.tsv"
printf '%s\n' "$CI_VERIFY_PLAN" > "$CI_VERIFY_PLAN_FILE"
rm -f "$CI_VERIFY_RESULTS_FILE"

CI_COMPILER_ENVELOPE_DIR=
case "${TYPELISP_CI_COMPILER_ENVELOPES:-0}" in
    0) ;;
    1 | local)
        CI_COMPILER_ENVELOPE_DIR=${TYPELISP_CI_COMPILER_ENVELOPE_DIR:-$ROOT/target/ci-stage-envelope}
        envelope_init=init
        if [ "$TYPELISP_CI_COMPILER_ENVELOPES" = local ]; then envelope_init=init-local; fi
        ci_timing_run compiler-envelope artifact-init \
            scripts/ci-compiler-artifact.sh "$envelope_init" "$ROOT" "$CI_COMPILER_ENVELOPE_DIR" "$HOST_OS" \
            "$CI_VERIFY_PLAN_FILE" "$CI_VERIFY_GATES" "$SEED_TYPELISP_BIN"
        ;;
    *) ci_verify_error "invalid compiler envelope mode"; exit 2 ;;
esac

# The reference envelope binds its assembly to the bootstrap parity role.
CI_REFERENCE_ENVELOPE_DIR=
case ",$CI_VERIFY_PLAN_IDS" in
    *,bootstrap-fixpoint,*) CI_REFERENCE_ENVELOPE_DIR=$CI_COMPILER_ENVELOPE_DIR ;;
esac

# Produced compilers and artifact paths are set only by the gate that produces
# them. Until that gate passes they name a path that cannot exist, so a missing
# need fails its consumer instead of falling back to some other compiler. A gate
# whose compiler column is `-` sees such a path as TYPELISP_BIN, so a gate that
# uses a compiler without naming one fails instead of falling back to the seed.
CI_VERIFY_UNPRODUCED="$ROOT/target/ci-verify-unproduced"
rm -rf "$CI_VERIFY_UNPRODUCED"
CI_VERIFY_NO_COMPILER="$CI_VERIFY_UNPRODUCED/gate-names-no-compiler"
rm -f "$CI_VERIFY_STAGE1_PATH_FILE" "$CI_VERIFY_STAGE2_PATH_FILE" \
    "$CI_VERIFY_OPT2_REFERENCE_PATH_FILE" "$CI_VERIFY_PROFILE_PATH_FILE"

# run_gate LABEL NEEDS COMPILER COMMAND
#   Run one gate in a subshell, so nothing it sets or exits reaches the next
#   gate of its worker, and set GATE_STATUS and GATE_ELAPSED (seconds).
run_gate() {
    TYPELISP_CI_TIMING_GATE=$1
    export TYPELISP_CI_TIMING_GATE
    if ci_timing_enabled; then
        ci_timing_set_now_ms
        start=$CI_TIMING_NOW_MS
    else
        start=$(date +%s)
    fi
    set +e
    (
        ci_verify_load_handoffs "$2" || exit 1
        case "$3" in
            stage2) gate_bin=$STAGE2_BIN ;;
            profile) gate_bin=$COMPILE_PROFILE_BIN ;;
            *) gate_bin=$CI_VERIFY_NO_COMPILER ;;
        esac
        if [ "$3" != - ] && [ ! -x "$gate_bin" ]; then
            ci_verify_error "$1 compiler was not produced by this run: $gate_bin"
            exit 126
        fi
        TYPELISP_BIN=$gate_bin
        export TYPELISP_BIN
        eval "$4"
    )
    GATE_STATUS=$?
    set -e
    if ci_timing_enabled; then
        ci_timing_set_now_ms
        end=$CI_TIMING_NOW_MS
        elapsed_ms=$((end - start))
        GATE_ELAPSED=$((elapsed_ms / 1000))
        ci_timing_record_elapsed all gate "$elapsed_ms" "$GATE_STATUS"
    else
        end=$(date +%s)
        GATE_ELAPSED=$((end - start))
    fi
}

gate_verdict() {
    if [ "$2" -eq 0 ]; then
        echo "[ci-verify] PASS $1 (${3}s)"
    else
        echo "[ci-verify] FAIL $1 (${3}s, exit $2)"
    fi
}

echo "[ci-verify] host=$HOST_OS seed=${SEED_TYPELISP_BIN:-<unused by this selection>}"

# Gates are the jobs of one bounded pool (scripts/lib-bounded-pool.sh), queued
# in table order with their needs, their memory column as the reservation and
# their locks. The memory column is a gate's measured process-tree peak with
# headroom; the pool admits a gate while the reservations of the running gates,
# plus its own, fit --memory-mib, but it does not enforce them. Pools inside
# gates still run every chunk under its enforced cap. Gates that share a lock
# write or read the same checkout paths, so they never run at once. One job
# runs the table in order and streams each gate's output. With more, a gate
# writes its output and timing rows to its own files; this shell prints each
# gate's output whole when it finishes, and merges the timing rows in table
# order.
CI_VERIFY_POOL="$ROOT/target/ci-verify-pool"
CI_VERIFY_QUEUE="$ROOT/target/ci-verify-queue.txt"
CI_VERIFY_BUDGET_MIB=0
: > "$CI_VERIFY_QUEUE"
while IFS=$TAB read -r gate_id gate_hosts gate_label gate_needs gate_compiler_kind gate_memory gate_locks gate_command; do
    if [ "$gate_locks" = - ]; then
        printf '%s|%s|%s\n' "$gate_id" "$gate_memory" "$gate_needs" >> "$CI_VERIFY_QUEUE"
    else
        printf '%s|%s|%s|%s\n' "$gate_id" "$gate_memory" "$gate_needs" "$gate_locks" >> "$CI_VERIFY_QUEUE"
    fi
    [ "$gate_memory" -le "$CI_VERIFY_BUDGET_MIB" ] || CI_VERIFY_BUDGET_MIB=$gate_memory
done < "$CI_VERIFY_PLAN_FILE"
# One job needs no memory budget: each gate runs alone.
if [ "$CI_VERIFY_JOBS" -gt 1 ]; then
    CI_VERIFY_BUDGET_MIB=$CI_VERIFY_MEMORY_MIB
    echo "[ci-verify] $CI_VERIFY_SELECTED_COUNT gates, up to $CI_VERIFY_JOBS at once within $CI_VERIFY_BUDGET_MIB MiB of reservations"
fi
bounded_pool_init "$CI_VERIFY_POOL" "$CI_VERIFY_BUDGET_MIB" "$CI_VERIFY_QUEUE" || exit 1
mkdir -p "$CI_VERIFY_POOL/logs" "$CI_VERIFY_POOL/timing" "$CI_VERIFY_POOL/elapsed"
CI_VERIFY_TIMING_FILE=${TYPELISP_CI_TIMING_FILE:-}

# The pool's job callback. Workers are background subshells, so gates read
# standard input from /dev/null.
bounded_pool_run_job() {
    while IFS=$TAB read -r job_id job_hosts job_label job_needs job_compiler_kind job_memory job_locks job_command; do
        [ "$job_id" != "$1" ] || break
    done < "$CI_VERIFY_PLAN_FILE"
    if [ "$job_id" != "$1" ]; then
        ci_verify_error "pool job names no planned gate: $1"
        return 1
    fi
    if ci_timing_enabled; then
        TYPELISP_CI_TIMING_FILE="$CI_VERIFY_POOL/timing/$1.tsv"
        export TYPELISP_CI_TIMING_FILE
    fi
    if [ "$CI_VERIFY_JOBS" -eq 1 ]; then
        echo
        echo "[ci-verify] START $job_label"
        run_gate "$job_label" "$job_needs" "$job_compiler_kind" "$job_command"
        gate_verdict "$job_label" "$GATE_STATUS" "$GATE_ELAPSED"
    else
        run_gate "$job_label" "$job_needs" "$job_compiler_kind" "$job_command" \
            > "$CI_VERIFY_POOL/logs/$1.log" 2>&1
    fi
    printf '%s\n' "$GATE_ELAPSED" > "$CI_VERIFY_POOL/elapsed/$1"
    return "$GATE_STATUS"
}

# Print a START line for each newly claimed gate and the whole output of each
# newly finished one, in table order.
CI_VERIFY_STARTED=,
CI_VERIFY_REPORTED=,
ci_verify_report() {
    while IFS=$TAB read -r report_id report_hosts report_label report_rest; do
        case "$CI_VERIFY_STARTED" in *",$report_id,"*) ;; *)
            [ -d "$CI_VERIFY_POOL/claims/$report_id" ] || continue
            CI_VERIFY_STARTED="$CI_VERIFY_STARTED$report_id,"
            echo "[ci-verify] START $report_label"
            ;;
        esac
        case "$CI_VERIFY_REPORTED" in *",$report_id,"*) continue ;; esac
        [ -f "$CI_VERIFY_POOL/results/$report_id" ] || continue
        CI_VERIFY_REPORTED="$CI_VERIFY_REPORTED$report_id,"
        read -r report_status < "$CI_VERIFY_POOL/results/$report_id"
        report_elapsed=?
        [ ! -f "$CI_VERIFY_POOL/elapsed/$report_id" ] ||
            read -r report_elapsed < "$CI_VERIFY_POOL/elapsed/$report_id"
        echo
        echo "[ci-verify] OUTPUT $report_label"
        cat "$CI_VERIFY_POOL/logs/$report_id.log" 2>/dev/null || true
        gate_verdict "$report_label" "$report_status" "$report_elapsed"
    done < "$CI_VERIFY_PLAN_FILE"
}

bounded_pool_start "$CI_VERIFY_POOL" "$CI_VERIFY_JOBS"
if [ "$CI_VERIFY_JOBS" -gt 1 ]; then
    while :; do
        ci_verify_report
        ci_verify_alive=0
        for ci_verify_pid in $BOUNDED_POOL_PIDS; do
            if kill -0 "$ci_verify_pid" 2>/dev/null; then
                ci_verify_alive=1
            fi
        done
        [ "$ci_verify_alive" -eq 1 ] || break
        sleep 2
    done
    ci_verify_report
fi
ci_verify_status=0
bounded_pool_join "$CI_VERIFY_POOL" || ci_verify_status=1

# Timing rows follow the table order whatever order the gates finished in.
if ci_timing_enabled; then
    TYPELISP_CI_TIMING_FILE=$CI_VERIFY_TIMING_FILE
    export TYPELISP_CI_TIMING_FILE
    while IFS=$TAB read -r merge_id merge_rest; do
        [ ! -s "$CI_VERIFY_POOL/timing/$merge_id.tsv" ] ||
            cat "$CI_VERIFY_POOL/timing/$merge_id.tsv" >> "$TYPELISP_CI_TIMING_FILE"
    done < "$CI_VERIFY_PLAN_FILE"
fi

# Every planned gate's outcome, in table order: its exit status, or
# unfinished/not-started. A CI lane seals it into its envelope receipt.
{
    printf 'id\tstatus\telapsed_s\n'
    while IFS=$TAB read -r result_id result_rest; do
        result_status=not-started
        result_elapsed=-
        if [ -f "$CI_VERIFY_POOL/results/$result_id" ]; then
            read -r result_status < "$CI_VERIFY_POOL/results/$result_id"
            [ ! -f "$CI_VERIFY_POOL/elapsed/$result_id" ] ||
                read -r result_elapsed < "$CI_VERIFY_POOL/elapsed/$result_id"
        elif [ -d "$CI_VERIFY_POOL/claims/$result_id" ]; then
            result_status=unfinished
        fi
        printf '%s\t%s\t%s\n' "$result_id" "$result_status" "$result_elapsed"
    done < "$CI_VERIFY_PLAN_FILE"
} > "$CI_VERIFY_RESULTS_FILE"

if [ "$ci_verify_status" -ne 0 ]; then
    echo >&2
    ci_verify_error "CI verification failed; no further gate started after the first failure:"
    ci_verify_first_failure=
    while IFS=$TAB read -r failed_id failed_hosts failed_label failed_rest; do
        if [ -f "$CI_VERIFY_POOL/results/$failed_id" ]; then
            read -r failed_status < "$CI_VERIFY_POOL/results/$failed_id"
            [ "$failed_status" != 0 ] || continue
            echo "[ci-verify]   FAIL $failed_label (exit $failed_status)" >&2
            [ -n "$ci_verify_first_failure" ] || ci_verify_first_failure=$failed_status
        elif [ -d "$CI_VERIFY_POOL/claims/$failed_id" ]; then
            echo "[ci-verify]   UNFINISHED $failed_label" >&2
        else
            echo "[ci-verify]   NOT STARTED $failed_label" >&2
        fi
    done < "$CI_VERIFY_PLAN_FILE"
    exit "${ci_verify_first_failure:-1}"
fi

# Build-invariance can run beside bootstrap parity. Publish its validated
# assembly only after both gates have passed and the parity role exists.
if [ -n "$CI_REFERENCE_ENVELOPE_DIR" ]; then
    case ",$CI_VERIFY_PLAN_IDS" in
        *,stage2-opt1-opt2-build-invariance,*)
            ci_verify_load_handoffs bootstrap-compiler,stage2-opt1-opt2-build-invariance
            ci_timing_run build-invariance-opt1-reference artifact-snapshot \
                scripts/ci-compiler-artifact.sh publish "$ROOT" "$CI_REFERENCE_ENVELOPE_DIR" \
                "$HOST_OS" build-invariance-opt1-reference "$OPT2_REFERENCE_ASM" "$STAGE2_BIN"
            ;;
    esac
fi

# A selection that does not close over the whole inventory proves only its own
# gates: it must not look like a verification to timing or log consumers.
# A CI lane's aggregator merges these partial rows into the one
# complete-verification row once every lane's gates are proven.
if [ "$CI_VERIFY_COMPLETE" != 1 ]; then
    if ci_timing_enabled; then
        ci_timing_set_now_ms
        TYPELISP_CI_TIMING_GATE='CI verification'
        ci_timing_record_elapsed all partial-verification "$((CI_TIMING_NOW_MS - CI_VERIFY_STARTED_MS))" 0
    fi
    echo
    echo "CI verification partial: $CI_VERIFY_SELECTED_COUNT of $CI_VERIFY_HOST_COUNT $HOST_OS gates passed; this is not a complete verification"
    exit 0
fi

if ci_timing_enabled; then
    ci_timing_record_verification_complete "$CI_VERIFY_STARTED_MS" 0
fi

echo
echo "CI verification passed"
