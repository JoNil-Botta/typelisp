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

cat > "$WORK/await-lock.sh" <<'SH'
#!/bin/sh
set -eu
pid_file=$1
attempt=0
while [ "$attempt" -lt 200 ]; do
    if [ -s "$pid_file" ] &&
        awk -v pid="$(cat "$pid_file")" '$2 == "->" && $6 == pid { found = 1 } END { exit !found }' /proc/locks
    then
        exit 0
    fi
    sleep 0.05
    attempt=$((attempt + 1))
done
exit 1
SH

check_guard_setup() {
    # Query SIGINT successfully, then fail the second disposition query.
    # The real query has no side effects. Change only its result.
    cat > "$case_dir/fault.gdb" <<'GDB'
set confirm off
set disable-randomization off
set debuginfod enabled off
set startup-with-shell off
set $locked = 0
set $queried_int = 0
set $injected = 0
catch syscall flock
commands
  silent
  if $rsi == 2 && (long) $rax == 0
    set $locked = 1
  end
  continue
end
catch syscall rt_sigaction
commands
  silent
  if $locked && $rsi == 0 && (long) $rax == 0
    if $rdi == 2
      set $queried_int = 1
    end
    if $rdi == 15 && $queried_int
      set $rax = -5
      set $injected = 1
    end
  end
  continue
end
catch syscall rename
commands
  silent
  if $locked
    printf "renamed after guard setup failed\n"
    quit 1
  end
  continue
end
run
if !$injected || $_exitcode != 1
  quit 1
end
GDB
    fault_log="$case_dir/fault.log"
    timeout 30s env --default-signal=INT,TERM gdb -nx -batch \
        -x "$case_dir/fault.gdb" --args "$@" > "$fault_log" 2>&1 ||
        fail "disposition fault did not fail before public rename (see $fault_log)"
    grep -F 'failed to defer cancellation during archive publication' "$fault_log"
    grep -F '"kind":"command-status","command":"build","exit_code":1}' "$fault_log"
    if grep -F '"kind":"artifact"' "$fault_log"; then
        fail "guard setup failure reported an artifact"
    fi
    diff -r "$case_dir/before-lib" "$lib/target"

    # An unopenable lock must also leave the generation intact.
    guard="$lib/target/dev.typelisp-artifact.lock"
    mv "$guard" "$case_dir/saved-lock"
    mkdir "$guard"
    status=0
    "$@" > "$case_dir/lock-failure.ndjson" || status=$?
    rmdir "$guard"
    mv "$case_dir/saved-lock" "$guard"
    [ "$status" -eq 1 ] || fail "build continued without the publication lock"
    grep -F 'lock package artifact directory' "$case_dir/lock-failure.ndjson"
    diff -r "$case_dir/before-lib" "$lib/target"
}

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

    if [ "$mode" = foreground ]; then
        check_guard_setup "$@"
    fi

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

probe_concurrent() {
    concurrent="$WORK/concurrent"
    mkdir -p "$concurrent/src" "$concurrent/committed"
    out="$concurrent/target/dev"
    cat > "$concurrent/typelisp.pkg" <<'PKG'
(package (name "archive_cancel") (version "1") (kind staticlib))
PKG
    source="$concurrent/src/lib.tl"
    printf '(define (answer) : i64 40)\n' > "$source"
    cp "$source" "$concurrent/cancel.tl"
    set -- "$COMPILER" build --manifest-path "$concurrent/typelisp.pkg" \
        --target linux-x86_64 --no-prebuilt-stdlib --opt-level 0 --message-format json
    "$@" > "$concurrent/initial.ndjson"
    cp "$out/libarchive_cancel.a" "$concurrent/old.a"
    cat > "$source" <<'TL'
(defmacro (unused-transform [value : Expr]) : Expr `(+ ,value 2))
(define (answer) : i64 42)
TL
    cp "$source" "$concurrent/success.tl"

    # Start the second build after the first backed up a public file. Observe
    # its actual blocked flock before letting the first publisher proceed.
    cat > "$concurrent/success.gdb" <<GDB
set confirm off
set disable-randomization off
set debuginfod enabled off
set startup-with-shell off
set \$paused = 0
set \$saved = 0
catch syscall rename
commands
  silent
  if !\$paused && (long) \$rax == 0
    shell cd "$concurrent" && cp cancel.tl src/lib.tl && touch start-peer && sh "$WORK/await-lock.sh" peer.pid
    if \$_shell_exitcode != 0
      printf "second publisher did not wait for the output lock\n"
      quit 1
    end
    set \$paused = 1
  end
  continue
end
catch syscall flock
commands
  silent
  if \$paused && \$rsi == 8 && (long) \$rax == -38
    shell cd "$out" && cp archive_cancel.s archive_cancel.tli archive_cancel.tlci libarchive_cancel.a libarchive_cancel.a.runtime-inputs "$concurrent/committed/"
    if \$_shell_exitcode != 0
      quit 1
    end
    set \$saved = 1
  end
  continue
end
run
if !\$saved || \$_exitcode != 0
  quit 1
end
GDB
    cat > "$concurrent/cancel.gdb" <<GDB
set confirm off
set disable-randomization off
set debuginfod enabled off
set startup-with-shell off
handle SIGTERM nostop noprint pass
set \$at_fingerprint = 0
set \$sent = 0
catch syscall flock
commands
  silent
  if \$rsi == 2 && (long) \$rax == -38
    pipe info inferiors | awk '\$1 == "*" && \$3 == "process" { print \$4 }' > "$concurrent/peer.pid"
  end
  continue
end
catch syscall rename
commands
  silent
  if !\$sent
    if (long) \$rax == -38
      set \$at_fingerprint = \$_regex((char *) \$rdi, ".*/f[.]runtime-inputs\$")
    else
      if \$at_fingerprint && (long) \$rax == 0
        shell test ! -e "$out/archive_cancel.tlci"
        if \$_shell_exitcode != 0
          printf "second publisher did not retire the first publisher's TLCI\n"
          quit 1
        end
        pipe info inferiors | awk '\$1 == "*" && \$3 == "process" { print \$4 }' | xargs -r kill -s TERM
        set \$sent = 1
      end
      set \$at_fingerprint = 0
    end
  end
  continue
end
run
if !\$sent
  quit 1
end
GDB
    (
        attempt=0
        until [ -e "$concurrent/start-peer" ]; do
            [ "$attempt" -lt 400 ] || exit 1
            sleep 0.05
            attempt=$((attempt + 1))
        done
        timeout 30s env --default-signal=INT,TERM gdb -nx -batch \
            -x "$concurrent/cancel.gdb" --args "$@" > "$concurrent/cancel.log" 2>&1
    ) &
    peer=$!
    status=0
    timeout 30s env --default-signal=INT,TERM gdb -nx -batch \
        -x "$concurrent/success.gdb" --args "$@" > "$concurrent/success.log" 2>&1 ||
        status=$?
    wait "$peer" || fail "concurrent cancellation probe failed (see $concurrent)"
    [ "$status" -eq 0 ] || fail "concurrent successful build failed (see $concurrent)"
    grep -F "Program terminated with signal SIGTERM" "$concurrent/cancel.log"
    grep -F "package archive publication cancelled" "$concurrent/cancel.log"
    if grep -F '"kind":"artifact"' "$concurrent/cancel.log"; then
        fail "concurrent cancelled build reported an artifact"
    fi
    cmp -s "$concurrent/old.a" "$out/libarchive_cancel.a" &&
        fail "concurrent successful build left the old archive"
    for file in "$concurrent/committed/"*; do
        cmp "$file" "$out/$(basename "$file")"
    done
    [ -z "$(find "$out" -name '.t[0-9]*')" ] || fail "concurrent build left a stage"
    cp "$concurrent/success.tl" "$source"
    "$@" > "$concurrent/fresh.ndjson"
    grep '"artifact_kind":"static-library".*"state":"fresh"' "$concurrent/fresh.ndjson"
}

probe_clean() {
    case_dir="$WORK/foreground"
    lib="$case_dir/lib"
    out="$lib/target/dev"
    printf '(define (answer) : i64 44)\n' > "$lib/src/lib.tl"
    cat > "$case_dir/clean.gdb" <<GDB
set confirm off
set disable-randomization off
set debuginfod enabled off
set startup-with-shell off
set \$paused = 0
catch syscall rename
commands
  silent
  if !\$paused && (long) \$rax == 0
    shell cd "$case_dir" && touch start-clean && sh "$WORK/await-lock.sh" clean.pid
    if \$_shell_exitcode != 0
      printf "clean did not wait for the output lock\n"
      quit 1
    end
    set \$paused = 1
  end
  continue
end
run
if !\$paused || \$_exitcode != 0
  quit 1
end
GDB
    (
        attempt=0
        until [ -e "$case_dir/start-clean" ]; do
            [ "$attempt" -lt 400 ] || exit 1
            sleep 0.05
            attempt=$((attempt + 1))
        done
        timeout 30s sh -c 'printf "%s\n" "$$" > "$1"; shift; exec "$@"' sh \
            "$case_dir/clean.pid" "$COMPILER" clean --manifest-path "$lib/typelisp.pkg" \
            --message-format json > "$case_dir/clean.ndjson"
    ) &
    cleaner=$!
    set -- "$COMPILER" build --manifest-path "$lib/typelisp.pkg" \
        --target linux-x86_64 --no-prebuilt-stdlib --opt-level 0 --message-format json
    status=0
    timeout 30s gdb -nx -batch -x "$case_dir/clean.gdb" --args "$@" \
        > "$case_dir/clean-build.log" 2>&1 || status=$?
    wait "$cleaner" || fail "clean after publication failed (see $case_dir)"
    [ "$status" -eq 0 ] || fail "build racing clean failed (see $case_dir/clean-build.log)"
    grep '"artifact_kind":"static-library".*"state":"rebuilt"' "$case_dir/clean-build.log"
    grep -F '"kind":"command-status","command":"clean","exit_code":0}' "$case_dir/clean.ndjson"
    [ ! -e "$out" ] || fail "clean left the profile directory"
    timeout 30s "$@" > "$case_dir/after-clean.ndjson"
    grep '"artifact_kind":"static-library".*"state":"rebuilt"' "$case_dir/after-clean.ndjson"
}

# Interrupt a build that has staged its interface and is about to check its inline
# tests. Its stage stays behind; the next build removes it, and keeps one whose
# `.previous` files an interrupted commit left for recovery.
probe_abandoned_stage() {
    signal=$1
    case_dir="$WORK/abandoned-$signal"
    out="$case_dir/target/dev"
    mkdir -p "$case_dir/src"
    cat > "$case_dir/typelisp.pkg" <<'PKG'
(package (name "abandoned") (version "1") (kind staticlib))
PKG
    cat > "$case_dir/src/lib.tl" <<'TL'
(define (answer) : i64 42)
(test answers (answer) unit)
TL
    cat > "$case_dir/kill.gdb" <<GDB
set confirm off
set disable-randomization off
set debuginfod enabled off
set startup-with-shell off
handle SIG$signal nostop noprint pass
set \$at_interface = 0
set \$sent = 0
catch syscall open
commands
  silent
  if !\$sent
    if (long) \$rax == -38
      set \$at_interface = \$_regex((char *) \$rdi, ".*/[.]t1/i[.]tli\$")
    else
      if \$at_interface && (long) \$rax >= 0
        pipe info inferiors | awk '\$1 == "*" && \$3 == "process" { print \$4 }' | xargs -r kill -s $signal
        set \$sent = 1
      end
      set \$at_interface = 0
    end
  end
  continue
end
run
if !\$sent
  quit 1
end
GDB
    set -- "$COMPILER" build --manifest-path "$case_dir/typelisp.pkg" \
        --target linux-x86_64 --no-prebuilt-stdlib --opt-level 0 --message-format json
    timeout 30s env --default-signal=INT,TERM gdb -nx -batch \
        -x "$case_dir/kill.gdb" --args "$@" > "$case_dir/killed.log" 2>&1 ||
        fail "could not kill the build after staging (see $case_dir/killed.log)"
    grep -F "Program terminated with signal SIG$signal" "$case_dir/killed.log"
    [ -d "$out/.t1/mods" ] || fail "killed build left no stage to sweep"
    mkdir "$out/.t2"
    printf 'backup\n' > "$out/.t2/r.a.previous"
    "$@" > "$case_dir/rebuilt.ndjson"
    grep '"artifact_kind":"static-library".*"state":"rebuilt"' "$case_dir/rebuilt.ndjson"
    [ "$(find "$out" -name '.t[0-9]*')" = "$out/.t2" ] ||
        fail "the next build did not keep exactly the stage with backups"
    [ "$(cat "$out/.t2/r.a.previous")" = backup ] || fail "the sweep changed a backup"
}

probe_signal_mask() {
    fixture="$WORK/signal-mask"
    "$COMPILER" build --direct "$ROOT/tests/fixtures/archive_cancel_linux.tl" \
        -o "$fixture" --target linux-x86_64 --opt-level 0 \
        --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" --no-prebuilt-stdlib
    env --default-signal=INT,TERM,PIPE "$fixture"
}

probe foreground INT 'r[.]a' linux-x86_64
probe batch TERM 'f[.]runtime-inputs' linux-x86_64
probe coff INT 'r[.]lib' windows-x86_64
probe_concurrent
probe_clean
probe_abandoned_stage INT
probe_abandoned_stage TERM
probe_signal_mask
printf 'Archive cancellation checks passed. Logs in %s\n' "$WORK"
