#!/usr/bin/env sh
# Private synchronization helpers for the package-lock CLI fixtures.
# Caller supplies fail() and WORKDIR with <label>.out/.err captures.

package_lock_wait_ready() {
    [ -f "$_wait_path" ] && grep -F -- "$_wait_text" "$_wait_path" >/dev/null
}

package_lock_wait_failure() {
    for _wait_stream in out err; do
        if [ -f "$WORKDIR/$_wait_label.$_wait_stream" ]; then
            echo "$_wait_label.$_wait_stream:" >&2
            sed 's/^/  /' "$WORKDIR/$_wait_label.$_wait_stream" >&2 || true
        fi
    done
    fail "$*"
}

wait_for_package_lock_text() {
    _wait_path=$1
    _wait_text=$2
    _wait_pid=$3
    _wait_label=$4
    _wait_attempt=0
    while [ "$_wait_attempt" -lt 600 ]; do
        package_lock_wait_ready && return 0
        if ! kill -0 "$_wait_pid" 2>/dev/null; then
            # The writer may publish and exit after our first observation.
            # Recheck the exact predicate after observing termination. The
            # caller still waits for and verifies each child's final status.
            package_lock_wait_ready && return 0
            package_lock_wait_failure "$_wait_label exited before publishing $_wait_text"
        fi
        sleep 0.1
        _wait_attempt=$((_wait_attempt + 1))
    done
    package_lock_wait_failure "$_wait_label did not publish $_wait_text within 60s"
}

# Terminate a paused native writer and set package_lock_killed_status to the
# status `wait` then reports. Under MSYS2 `$!` names the Cygwin exec stub of
# the native child, and `kill -9` is emulated by a signal packet that Cygwin
# routes through that stub's pinfo (sig_send: OpenProcess of the stored
# Windows pid, then DuplicateHandle of its signal pipe). CI lane windows-1
# saw the lane's own bash end with Windows status 2304, which pinfo::exit
# produces for SIGKILL of a natively started MSYS process: the packet reached
# a process other than the writer. TerminateProcess on the writer's own
# Windows pid involves no Cygwin signal and no other process; the stub then
# reports the native exit code 1.
package_lock_kill_writer() {
    if [ -r "/proc/$1/winpid" ]; then
        _kill_winpid=$(tr -cd '0-9' <"/proc/$1/winpid") && [ -n "$_kill_winpid" ] || return 1
        taskkill //F //PID "$_kill_winpid" >/dev/null || return 1
        package_lock_killed_status=1
    else
        kill -9 "$1" || return 1
        package_lock_killed_status=137
    fi
}

# Kill the native writer while it still holds the OS guard. Probe readiness
# lives outside the package and every invocation uses a fresh marker. The
# writer blocks while the release file exists, so it is still running when
# terminated; its status and empty stderr prove it neither finished nor
# failed on its own (a pause timeout or I/O error reports on stderr).
interrupt_package_edit() {
    phase=$1
    rm -f "$edit_release.ready"
    : > "$edit_release"
    TYPELISP_PACKAGE_LOCK_TEST_PAUSE="$phase" TYPELISP_PACKAGE_LOCK_TEST_RELEASE_FILE="$(cc_native_path "$edit_release")" \
        "$edit_writer" "$edit_root" "$edit_new" "$edit_lock" >"$WORKDIR/edit.out" 2>"$WORKDIR/edit.err" &
    edit_pid=$!
    wait_for_package_lock_text "$edit_release.ready" ready "$edit_pid" edit
    package_lock_kill_writer "$edit_pid" || package_lock_wait_failure "could not terminate edit writer at $phase"
    edit_status=0
    wait "$edit_pid" || edit_status=$?
    [ "$edit_status" = "$package_lock_killed_status" ] && [ ! -s "$WORKDIR/edit.err" ] ||
        package_lock_wait_failure "edit writer was not interrupted at $phase (status $edit_status)"
}

verify_package_edit_interruptions() {
    WORKDIR=$1
    edit_writer=$2
    edit_compiler=$3
    edit_root="$WORKDIR/package space"
    case $(uname -s) in Linux*) edit_root="$WORKDIR/package café" ;; esac
    edit_new="$WORKDIR/new.pkg"
    edit_lock="$WORKDIR/new.lock"
    edit_release="$WORKDIR/edit.release"
    edit_claim="$edit_root/target/typelisp/locks/package-lock.writer-lock.claimed"
    edit_area="$edit_root/.typelisp-package-edit"
    edit_manifest="$edit_root/typelisp.pkg"
    mkdir -p "$edit_root"
    echo sentinel >"$WORKDIR/outside"
    cp "$WORKDIR/outside" "$edit_root/typelisp.lock.stage.123.1.0"
    for phase in before-stage after-claim after-area after-image-0 after-image-1 after-image-2 after-image-3 before-journal after-journal before-manifest-replace after-manifest before-lock-replace after-lock after-journal-removal after-cleanup; do
        cp "$WORKDIR/old.pkg" "$edit_manifest"
        rm -f "$edit_root/typelisp.lock"
        interrupt_package_edit "$phase"
        if [ "$phase" = after-manifest ]; then
            rm -rf "$edit_root/target"
            find "$edit_root" -printf '%p|%y|%s|%T@\n' | LC_ALL=C sort >"$WORKDIR/cache.before"
            "$edit_compiler" cache location --manifest-path "$edit_manifest" >"$WORKDIR/location" || fail "cache location failed during pending edit"
            status=0
            "$edit_compiler" cache status --manifest-path "$edit_manifest" --message-format json >"$WORKDIR/status" || status=$?
            [ "$status" = 1 ] && jq -es 'any(.[]; .kind == "cache-lock" and .state == "unavailable") and all(.[]; .kind != "cache-reference" and .kind != "cache-orphan") and .[-1].exit_code == 1' "$WORKDIR/status" >/dev/null || fail "cache status used an interrupted edit"
            find "$edit_root" -printf '%p|%y|%s|%T@\n' | LC_ALL=C sort >"$WORKDIR/cache.after"
            cmp "$WORKDIR/cache.before" "$WORKDIR/cache.after" || fail "cache query changed the pending edit"
        fi
        if [ "$phase" = after-journal-removal ]; then
            # Cleanup may have removed any prefix before process death.
            rm "$edit_area/image.0" "$edit_area/image.1"
        fi
        "$edit_compiler" config show --manifest-path "$edit_manifest" >"$WORKDIR/config" || fail "reader could not recover at $phase"
        if [ "$phase" = after-manifest ]; then
            "$edit_compiler" cache status --manifest-path "$edit_manifest" --message-format json >"$WORKDIR/status" || fail "cache status failed after recovery"
            jq -es 'any(.[]; .kind == "cache-lock" and .state == "present") and ([.[] | select(.kind == "cache-reference") | [.dependency,.commit]] == [["recovered","2222222222222222222222222222222222222222"]]) and .[-1].exit_code == 0' "$WORKDIR/status" >/dev/null || fail "cache status missed recovered lock"
        fi
        case "$phase" in
            after-journal|before-manifest-replace|after-manifest|before-lock-replace|after-lock|after-journal-removal|after-cleanup)
                cmp "$edit_manifest" "$edit_new" && cmp "$edit_root/typelisp.lock" "$edit_lock" || fail "incomplete new pair at $phase" ;;
            *)
                cmp "$edit_manifest" "$WORKDIR/old.pkg" && [ ! -e "$edit_root/typelisp.lock" ] || fail "incomplete old pair at $phase" ;;
        esac
        [ ! -e "$edit_claim" ] && [ ! -e "$edit_area" ] || fail "leaked edit state at $phase"
        grep -qx sentinel "$WORKDIR/outside" && cmp "$WORKDIR/outside" "$edit_root/typelisp.lock.stage.123.1.0" || fail "sentinel changed at $phase"
    done
    cp "$WORKDIR/old.pkg" "$edit_manifest"
    rm "$edit_root/typelisp.lock"
    interrupt_package_edit after-manifest
    echo external >"$edit_root/typelisp.lock"
    if "$edit_compiler" config show --manifest-path "$edit_manifest" >"$WORKDIR/config" 2>"$WORKDIR/conflict"; then fail "accepted conflicting edit"; fi
    grep -F 'changed since resolution' "$WORKDIR/conflict" && grep -qx external "$edit_root/typelisp.lock" || fail "external edit lost"
    rm "$edit_root/typelisp.lock"
    cp "$edit_area/journal" "$WORKDIR/saved-journal"
    echo '../../outside' >"$edit_area/journal"
    if "$edit_compiler" config show --manifest-path "$edit_manifest" >"$WORKDIR/config" 2>"$WORKDIR/conflict"; then fail "accepted malformed journal"; fi
    grep -F 'malformed journal' "$WORKDIR/conflict" && [ ! -e "$edit_root/typelisp.lock" ] || fail "malformed journal changed destination"
    cp "$WORKDIR/saved-journal" "$edit_area/journal"
    mv "$edit_area/image.2" "$WORKDIR/saved-image"
    mkdir "$edit_area/image.2"
    if "$edit_compiler" config show --manifest-path "$edit_manifest" >"$WORKDIR/config" 2>"$WORKDIR/conflict"; then fail "accepted directory image"; fi
    grep -Fq 'expected a regular file' "$WORKDIR/conflict" || fail "image recovery reason lost"
    rmdir "$edit_area/image.2" && mv "$WORKDIR/saved-image" "$edit_area/image.2"
    case $(uname -s) in
        Linux*)
            mv "$edit_area/image.3" "$WORKDIR/outside-image"
            cp "$WORKDIR/outside-image" "$WORKDIR/expected-image"
            ln -s "$WORKDIR/outside-image" "$edit_area/image.3"
            if "$edit_compiler" config show --manifest-path "$edit_manifest" >"$WORKDIR/config" 2>"$WORKDIR/conflict"; then fail "accepted linked stage"; fi
            grep -Fq 'expected a regular file' "$WORKDIR/conflict" && cmp "$WORKDIR/expected-image" "$WORKDIR/outside-image" || fail "linked stage recovery changed outside data"
            rm "$edit_area/image.3" && mv "$WORKDIR/outside-image" "$edit_area/image.3" ;;
    esac
    "$edit_compiler" config show --manifest-path "$edit_manifest" >"$WORKDIR/config" || fail "retry failed"
    cmp "$edit_root/typelisp.lock" "$edit_lock" || fail "retry failed to complete the pair"
    # A manifest-only command arriving between renames waits for the writer.
    cp "$WORKDIR/old.pkg" "$edit_manifest" && rm "$edit_root/typelisp.lock"
    rm -f "$edit_release.ready"; : >"$edit_release"
    TYPELISP_PACKAGE_LOCK_TEST_PAUSE=after-manifest TYPELISP_PACKAGE_LOCK_TEST_RELEASE_FILE="$(cc_native_path "$edit_release")" \
        "$edit_writer" "$edit_root" "$edit_new" "$edit_lock" >"$WORKDIR/edit.out" 2>"$WORKDIR/edit.err" &
    edit_pid=$!
    wait_for_package_lock_text "$edit_release.ready" ready "$edit_pid" edit
    (echo ready >"$WORKDIR/reader.ready"; exec "$edit_compiler" config show --manifest-path "$edit_manifest") >"$WORKDIR/reader.out" 2>"$WORKDIR/reader.err" &
    reader_pid=$!
    wait_for_package_lock_text "$WORKDIR/reader.ready" ready "$reader_pid" reader
    sleep 1
    kill -0 "$reader_pid" || fail "reader passed a writer between replacements"
    rm "$edit_release"
    wait "$edit_pid" && wait "$reader_pid" || fail "overlapping reader or writer failed"
    cmp "$edit_root/typelisp.lock" "$edit_lock" && cmp "$WORKDIR/config" "$WORKDIR/reader.out" || fail "reader generation mismatch"
    # Resolve from the admitted generation after a cooperating edit changes both files.
    mkdir -p "$edit_root/src"
    echo '(define (main) : i64 0)' >"$edit_root/src/main.tl"
    cp "$WORKDIR/old.pkg" "$edit_manifest"
    rm "$edit_root/typelisp.lock"
    rm -f "$edit_release.ready"; : >"$edit_release"
    TYPELISP_PACKAGE_LOCK_TEST_PAUSE=after-admission TYPELISP_PACKAGE_LOCK_TEST_RELEASE_FILE="$(cc_native_path "$edit_release")" \
        "$edit_compiler" build --locked --manifest-path "$edit_manifest" >"$WORKDIR/locked.out" 2>"$WORKDIR/locked.err" &
    reader_pid=$!
    wait_for_package_lock_text "$edit_release.ready" ready "$reader_pid" locked
    winner_lock="$WORKDIR/winner.lock"
    echo '(typelisp-lock (version "v2") (dependencies (dependency (alias "winner") (url "https://github.com/a/b.git") (pin (branch "main")) (context normal) (targets all) (commit "1111111111111111111111111111111111111111"))))' >"$winner_lock"
    "$edit_writer" "$edit_root" "$edit_new" "$winner_lock" || fail "concurrent edit failed"
    rm "$edit_release"
    wait "$reader_pid" || package_lock_wait_failure "admitted locked build failed"
    grep -Fq before "$WORKDIR/locked.out" && cmp "$edit_manifest" "$edit_new" && cmp "$edit_root/typelisp.lock" "$winner_lock" || fail "locked build lost admitted generation"
    # Both proposals captured the same generation before the second writer
    # publishes. Include the stale no-op and a manifest-only different winner.
    for race in equivalent manifest-conflict stale-noop; do
        cp "$WORKDIR/old.pkg" "$edit_manifest" && rm -f "$edit_root/typelisp.lock"
        first_manifest="$edit_new"; first_lock="$edit_lock"
        if [ "$race" = stale-noop ]; then first_manifest="$WORKDIR/old.pkg"; first_lock=-; fi
        rm -f "$edit_release.ready"; : >"$edit_release"
        TYPELISP_PACKAGE_LOCK_TEST_PAUSE=before-lock TYPELISP_PACKAGE_LOCK_TEST_RELEASE_FILE="$(cc_native_path "$edit_release")" \
            "$edit_writer" "$edit_root" "$first_manifest" "$first_lock" >"$WORKDIR/edit.out" 2>"$WORKDIR/edit.err" &
        first_pid=$!
        wait_for_package_lock_text "$edit_release.ready" ready "$first_pid" edit
        winner_manifest="$edit_new"
        if [ "$race" = manifest-conflict ]; then winner_manifest="$WORKDIR/old.pkg"; fi
        "$edit_writer" "$edit_root" "$winner_manifest" "$edit_lock" || fail "winner failed: $race"
        rm "$edit_release"
        if wait "$first_pid"; then
            [ "$race" = equivalent ] || fail "stale writer succeeded: $race"
        else
            [ "$race" != equivalent ] && grep -Fq 'changed since resolution' "$WORKDIR/edit.err" || fail "unexpected writer failure: $race"
        fi
        cmp "$edit_manifest" "$winner_manifest" && cmp "$edit_root/typelisp.lock" "$edit_lock" || fail "winner lost: $race"
    done
    touch -r "$edit_manifest" "$WORKDIR/manifest.mtime"
    touch -r "$edit_lock" "$edit_root/typelisp.lock"
    sleep 2
    "$edit_writer" "$edit_root" "$edit_new" "$edit_lock" || fail "unchanged pair failed"
    [ ! "$edit_manifest" -nt "$WORKDIR/manifest.mtime" ] && [ ! "$WORKDIR/manifest.mtime" -nt "$edit_manifest" ] || fail "unchanged manifest was rewritten"
    "$edit_writer" "$edit_root" "$WORKDIR/old.pkg" "$edit_lock" || fail "manifest-only edit failed"
    [ ! "$edit_root/typelisp.lock" -nt "$edit_lock" ] && [ ! "$edit_lock" -nt "$edit_root/typelisp.lock" ] || fail "manifest-only edit rewrote lock"
    echo invalid >"$WORKDIR/invalid"
    if "$edit_writer" "$edit_root" "$WORKDIR/invalid" "$edit_lock"; then fail "accepted invalid manifest"; fi
    if "$edit_writer" "$edit_root" "$edit_new" "$WORKDIR/invalid"; then fail "accepted invalid lock"; fi
    cmp "$edit_manifest" "$WORKDIR/old.pkg" && cmp "$edit_root/typelisp.lock" "$edit_lock" || fail "failed validation changed package"
    mkdir "$edit_area"
    echo peer >"$edit_area/replace"
    if "$edit_writer" "$edit_root" "$edit_new" -; then fail "overwrote unclaimed area"; fi
    grep -qx peer "$edit_area/replace" || fail "unowned stage changed"
    rm "$edit_area/replace" && rmdir "$edit_area"
    "$edit_writer" "$edit_root" "$edit_new" - || fail "optional lock removal failed"
    cmp "$edit_manifest" "$edit_new" && [ ! -e "$edit_root/typelisp.lock" ] || fail "lock removal left an incomplete pair"
}
