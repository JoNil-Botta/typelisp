#!/usr/bin/env sh
# Interruption helpers for the application corpus (#7772), sourced by case
# steps with `sh . "{{root}}/scripts/app-corpus-interrupt.sh"`.
#
# A workflow's processes all inherit its stdout and stderr. Both go to one pipe
# here, so the pipe reaches end-of-file only after every process of the tree,
# however deep, has exited. That check needs no process listing and behaves the
# same on Linux and Windows.

# app_tree_watch OUT WAIT GRACE -- COMMAND [ARG ...]
# Runs COMMAND with stdin from /dev/null and its output captured in OUT, and
# waits up to WAIT seconds for COMMAND to exit. Its status is then in OUT.status
# and app_tree_survivor is 0 when the output pipe closed within GRACE more
# seconds, or 1 when a descendant still holds it. In that case the pipe reader
# stays alive as app_tree_reader, so the caller can end the survivor and call
# app_tree_closed to confirm it is gone.
app_tree_watch() {
    _at_out=$1
    _at_wait=$2
    _at_grace=$3
    shift 4
    rm -f "$_at_out" "$_at_out.status"
    { "$@" < /dev/null; echo "$?" > "$_at_out.status"; } 2>&1 | cat > "$_at_out" &
    app_tree_reader=$!
    _at_ticks=0
    while [ ! -s "$_at_out.status" ]; do
        if [ "$_at_ticks" -ge $((_at_wait * 10)) ]; then
            echo "app-interrupt: command did not exit within ${_at_wait}s" >&2
            return 1
        fi
        sleep 0.1
        _at_ticks=$((_at_ticks + 1))
    done
    app_tree_survivor=0
    app_tree_closed "$_at_grace" || app_tree_survivor=1
}

# app_tree_closed GRACE: whether the watched pipe closes within GRACE seconds.
app_tree_closed() {
    _at_ticks=0
    while kill -0 "$app_tree_reader" 2>/dev/null; do
        [ "$_at_ticks" -lt $(($1 * 10)) ] || return 1
        sleep 0.1
        _at_ticks=$((_at_ticks + 1))
    done
    wait "$app_tree_reader" 2>/dev/null || true
}

# app_tree_self_check DIR: the watch must report a deliberately leaked child
# and see the pipe close once that child is ended.
app_tree_self_check() {
    app_tree_watch "$1/leak-self-check.out" 10 1 -- \
        sh -c 'sleep 30 & echo "$!" > "$1"' sh "$1/leak-self-check.pid" || return 1
    [ "$app_tree_survivor" -eq 1 ] || {
        echo "app-interrupt: self-check did not observe the leaked sleep" >&2
        return 1
    }
    kill "$(cat "$1/leak-self-check.pid")"
    app_tree_closed 10 || {
        echo "app-interrupt: self-check pipe stayed open after ending the leaked sleep" >&2
        return 1
    }
}

# app_interrupt_contained ROOT DIR OUT TIMEOUT -- COMMAND [ARG ...]
# Runs COMMAND in DIR (case `sh` steps run in the checkout, not the case's
# cwd) in the process-tree containment of
# scripts/run-memory-bounded.sh, which ends the whole tree after TIMEOUT
# seconds, and fails unless the containment timed out (status 124) and no
# process of the tree survived it. The memory cap only keeps a runaway tree
# from exhausting the runner; it is not a memory budget for the command
# (the Windows compiler commits arenas in 4 MiB steps and peaked within
# 1 MiB of a 512 MiB cap).
app_interrupt_contained() {
    _ai_root=$1
    _ai_dir=$2
    _ai_out=$3
    _ai_timeout=$4
    shift 5
    app_tree_watch "$_ai_out" $((_ai_timeout + 30)) 10 -- \
        "$_ai_root/scripts/run-memory-bounded.sh" --limit-mib 768 \
        --timeout-seconds "$_ai_timeout" --working-directory "$_ai_dir" --report "$_ai_out.report" -- "$@" || return 1
    if [ "$app_tree_survivor" -ne 0 ]; then
        echo "app-interrupt: a process of the interrupted tree survived its containment" >&2
        return 1
    fi
    _ai_status=$(cat "$_ai_out.status")
    [ "$_ai_status" = 124 ] || {
        echo "app-interrupt: expected the containment timeout (124), got $_ai_status" >&2
        sed 's/^/  /' "$_ai_out" >&2
        return 1
    }
}
