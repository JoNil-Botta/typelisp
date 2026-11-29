# Run correctness jobs through the bounded pool and replay their diagnostics in
# queue order. A case failure is recorded separately so a later case finishing
# first cannot suppress the diagnostics of an earlier case.
. "$ROOT/scripts/lib-bounded-pool.sh"

correctness_pool_validate_workers() {
    case "$2" in
        [1-8]) ;;
        *)
            printf '%s must be an integer from 1 to 8: %s\n' "$1" "$2" >&2
            exit 2
            ;;
    esac
}

bounded_pool_run_job() {
    _cp_log="$CORRECTNESS_POOL_DIR/$1"
    # Keep errexit active in the case while the worker records its status.
    set +e
    (set -e; correctness_pool_job "$1") > "$_cp_log.stdout" 2> "$_cp_log.stderr"
    _cp_status=$?
    set -e
    printf '%s\n' "$_cp_status" > "$_cp_log.status"
}

correctness_pool_cleanup() {
    if [ -n "${BOUNDED_POOL_PIDS:-}" ]; then
        bounded_pool_stop "$CORRECTNESS_POOL_DIR/pool"
    fi
    rm -rf "$CORRECTNESS_POOL_DIR"
}

# Read a bounded-pool queue on stdin. Each cap of 1 represents one worker slot.
correctness_pool_run() {
    CORRECTNESS_POOL_DIR=$(mktemp -d "$1/.correctness-pool.XXXXXX")
    BOUNDED_POOL_PIDS=
    trap correctness_pool_cleanup 0
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    cat > "$CORRECTNESS_POOL_DIR/queue"
    bounded_pool_init "$CORRECTNESS_POOL_DIR/pool" "$2" "$CORRECTNESS_POOL_DIR/queue"
    bounded_pool_start "$CORRECTNESS_POOL_DIR/pool" "$2"
    bounded_pool_join "$CORRECTNESS_POOL_DIR/pool"
    while IFS='|' read -r _cp_job _cp_rest; do
        _cp_log="$CORRECTNESS_POOL_DIR/$_cp_job"
        cat "$_cp_log.stdout"
        cat "$_cp_log.stderr" >&2
        read -r _cp_status < "$_cp_log.status"
        [ "$_cp_status" -eq 0 ] || return "$_cp_status"
    done < "$CORRECTNESS_POOL_DIR/queue"
    correctness_pool_cleanup
    trap - 0 HUP INT TERM
}

correctness_pool_cases() {
    awk '{ print "case-" $0 "|1" }' "$3" > "$1/correctness.queue"
    correctness_pool_run "$1" "$2" < "$1/correctness.queue"
}
