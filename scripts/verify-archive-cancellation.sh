#!/usr/bin/env sh
# Linux regression using GDB to send a real signal between publication steps.
# Run with TYPELISP_BIN set to a bootstrapped compiler.
set -eu
export LC_ALL=C

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
GATE_FAIL_PREFIX='archive cancellation: '
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
command -v gdb >/dev/null || fail "this regression requires GDB"

WORK_ROOT="$ROOT/target/exp/archive-cancellation"
mkdir -p "$WORK_ROOT"
WORK=$(mktemp -d "$WORK_ROOT/run.XXXXXX")
mkdir -p "$WORK/config/typelisp" "$WORK/tmp"
export XDG_CONFIG_HOME="$WORK/config"
export TMPDIR="$WORK/tmp"
printf '{"version":1,"jobs":2}\n' > "$XDG_CONFIG_HOME/typelisp/config.json"

probe() {
    mode=$1
    signal=$2
    stage_file=$3
    target=$4
    case_dir="$WORK/$mode"
    lib="$case_dir/lib"
    mkdir -p "$lib/src" "$case_dir/app/src"
    cat > "$lib/typelisp.pkg" <<'PKG'
(package (name "archive_cancel") (version "1") (kind staticlib))
PKG
    cat > "$lib/src/lib.tl" <<'TL'
(defmacro (unused-transform [value : Expr]) : Expr `(+ ,value 1))
(define (answer) : i64 42)
TL
    manifest="$lib/typelisp.pkg"
    archive=libarchive_cancel.a
    if [ "$target" = windows-x86_64 ]; then
        archive=archive_cancel.lib
    fi
    if [ "$mode" = batch ]; then
        manifest="$case_dir/app/typelisp.pkg"
        cat > "$manifest" <<'PKG'
(package (name "consumer") (version "1") (kind bin)
  (dependencies (dep "../lib")))
PKG
        cat > "$case_dir/app/src/main.tl" <<'TL'
(import dep.src.lib as lib)
(define (main) : i64 (lib.answer))
TL
    fi

    set -- "$COMPILER" build --manifest-path "$manifest" --target "$target" \
        --no-prebuilt-stdlib --opt-level 0 --message-format json
    "$@" > "$case_dir/initial.ndjson"
    out="$lib/target/dev"
    for file in archive_cancel.s archive_cancel.tli archive_cancel.tlci "$archive" "$archive.runtime-inputs"; do
        [ -f "$out/$file" ] || fail "initial build did not produce $file"
    done
    cp -R "$lib/target" "$case_dir/before-lib"
    if [ "$mode" = batch ]; then
        cp -R "$case_dir/app/target" "$case_dir/before-app"
    fi
    cat > "$lib/src/lib.tl" <<'TL'
(define (answer) : i64 43)
(define (another-export) : i64 9)
TL

    debugger="$case_dir/cancel.gdb"
    cat > "$debugger" <<GDB
set confirm off
set disable-randomization off
set debuginfod enabled off
set startup-with-shell off
handle SIG$signal nostop noprint pass
set \$at_publication_rename = 0
set \$sent = 0
catch syscall rename
commands
  silent
  if !\$sent
    if (long) \$rax == -38
      set \$at_publication_rename = \$_regex((char *) \$rdi, ".*/$stage_file\$")
    else
      if \$at_publication_rename && (long) \$rax == 0
        pipe info inferiors | awk '\$1 == "*" && \$3 == "process" { print \$4 }' | xargs -r kill -s $signal
        set \$sent = 1
        printf "sent SIG$signal after staged rename\n"
      end
      set \$at_publication_rename = 0
    end
  end
  continue
end
GDB
    if [ "$mode" = batch ]; then
        # The first vfork probes the compiler's --version. The next starts
        # the dependency worker. Detach the parent so it can observe the exit.
        cat >> "$debugger" <<'GDB'
set $forks = 0
catch vfork
commands
  silent
  set $forks = $forks + 1
  if $forks == 2
    set follow-fork-mode child
  end
  continue
end
run
if !$sent
  continue
end
GDB
    else
        printf 'run\n' >> "$debugger"
    fi
    cat >> "$debugger" <<'GDB'
if !$sent
  quit 1
end
GDB

    canceled="$case_dir/canceled.log"
    # Bounded CI can launch the script from an asynchronous shell list with
    # SIGINT ignored. Start the debugger with foreground signal dispositions.
    # Drain to EOF so the detached scheduler has finished writing its status.
    {
        timeout 30s env --default-signal=INT,TERM \
            gdb -nx -batch -x "$debugger" --args "$@" ||
            printf 'failed\n' > "$case_dir/debugger-status"
    } 2>&1 | cat > "$canceled"
    [ ! -e "$case_dir/debugger-status" ] ||
        fail "could not signal $mode at publication (see $canceled)"
    grep -F "Program terminated with signal SIG$signal" "$canceled"
    diff -r "$case_dir/before-lib" "$lib/target"
    [ -z "$(find "$case_dir" -name typelisp.lock)" ] || fail "build left a package lockfile"
    if [ "$mode" = batch ]; then
        diff -r "$case_dir/before-app" "$case_dir/app/target"
        grep -F '"kind":"command-status","command":"build","exit_code":143}' "$canceled"
        grep -F 'package dependency `archive_cancel` failed with status 143' "$canceled"
    elif grep -F '"kind":"command-status"' "$canceled"; then
        fail "signal-terminated foreground build emitted command status"
    fi
    grep -F 'package archive publication cancelled' "$canceled"
    if grep -F '"kind":"artifact"' "$canceled"; then
        fail "cancelled build reported an artifact"
    fi

    "$@" > "$case_dir/rebuilt.ndjson"
    grep '"artifact_kind":"static-library".*"state":"rebuilt"' "$case_dir/rebuilt.ndjson"
    if cmp -s "$case_dir/before-lib/dev/$archive" "$out/$archive"; then
        fail "retry kept the old archive"
    fi
    [ ! -e "$out/archive_cancel.tlci" ] || fail "retry failed to retire the TLCI"
    for stage in "$out"/.t[0-9]*; do
        [ ! -e "$stage" ] || fail "retry left a staging directory"
    done
    "$@" > "$case_dir/fresh.ndjson"
    grep '"artifact_kind":"static-library".*"state":"fresh"' "$case_dir/fresh.ndjson"
}

probe foreground INT 'r[.]a' linux-x86_64
probe batch TERM 'f[.]runtime-inputs' linux-x86_64
probe coff INT 'r[.]lib' windows-x86_64
printf 'Archive cancellation checks passed. Logs in %s\n' "$WORK"
