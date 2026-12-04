#!/usr/bin/env sh

# Linux resident-memory limits for compiler gates and probes.
#
# The only enforcement backend is cgroup v2 memory under the user systemd
# manager: memory.max is a kernel-enforced limit over the complete process tree
# and swap is disabled so the result stays resident. A host without a usable
# user manager that delegates memory fails closed; nothing falls back to an
# unbounded run.
#
# Invocation hierarchy (#7793). A top-level invocation is a transient service
# with its memory controller delegated to it (Delegate=memory and
# DelegateSubgroup=, systemd 254 or newer). Its workload runs in the leaf
# `workload/tlmem-run` of the unit's cgroup; `workload` carries the requested
# memory.max with memory.swap.max=0 and memory.oom.group=1. A call made from a
# `tlmem-run` leaf is nested. It starts no unit, because the user manager would
# place one beside the outer unit and outside its cap. Instead it creates its
# own node `tlmem-<pid>-<n>` beside that leaf, runs its command there under its
# own limits, and removes the node afterwards. Every enclosing workload node
# therefore charges, caps and measures all of its nested calls, concurrent ones
# included. Inner limits still apply, the outer cap bounds their aggregate, and
# memory.peak is a measured peak of the whole subtree. An outer OOM, timeout or
# unit stop terminates the nested work along with the outer workload. Units use
# OOMPolicy=continue because systemd counts an inner node's OOM kill as one of
# its own; memory.oom.group on each workload node still makes an OOM at that
# node's limit fatal to its whole subtree.
#
# The caller's own cgroup from /proc/self/cgroup is the authority, and a
# workload cannot lose it by clearing its environment. Every workload inherits
# TYPELISP_LINUX_MEMORY_LIMIT_NODE, which serves only to detect a lost
# hierarchy: a caller that inherited it but is not in a `tlmem-run` leaf fails
# closed instead of starting a unit outside the cap.
#
# linux_memory_limit_sample_process_group runs beside a capped workload node
# in a delegated cgroup (see run-memory-bounded.sh). It launches the command
# in a new process group and samples its workload cgroup v2 subtree
# (memory.current and cgroup.procs, using /proc/<pid>/statm only when needed)
# to report a trustworthy peak without host-wide process scans, terminating
# the group if observed RSS crosses the same ceiling. A launch gate
# keeps user code suspended until process-group isolation and the first
# successful memory sample are established. It never caps virtual address
# space, which avoids the mmap-reservation failures RLIMIT_AS causes. Under
# linux_memory_limit_run_sampled a workload OOM cannot select the sampler or
# its helpers, which record the workload node's exact peak before exiting.

LINUX_MEMORY_LIMIT_BACKEND=${LINUX_MEMORY_LIMIT_BACKEND:-}
# Result of the most recent call, independent of its numeric workload status.
LINUX_MEMORY_LIMIT_REASON=wrapper-failure
_linux_memory_limit_sampled=0
_linux_memory_limit_node_count=0
_linux_memory_limit_page_kib=

# Configure the new, empty cgroup $1 as a workload node: memory.max $2, no
# swap, memory.oom.group $3, the memory controller for its children, and its
# first leaf $4. A top-level unit's launch program runs it too.
_linux_memory_limit_node_program='echo "$2" > "$1/memory.max" &&
    echo 0 > "$1/memory.swap.max" &&
    echo "$3" > "$1/memory.oom.group" &&
    echo +memory > "$1/cgroup.subtree_control" &&
    mkdir "$1/$4"'

# The workload launcher of a top-level direct unit, started in its
# DelegateSubgroup=launch leaf: build the workload node, move into its
# tlmem-run leaf and exec the command. Arguments: the node program, the limit
# in bytes, then the command. Nothing has run if it exits 2 with a diagnostic.
_linux_memory_limit_launch_program='cgroup=
while read -r line; do
    case $line in 0::*) cgroup="/sys/fs/cgroup${line#0::}" ;; esac
done < /proc/self/cgroup
case $cgroup in
    */launch) unit=${cgroup%/launch} ;;
    *)
        echo "Linux memory limiting requires systemd DelegateSubgroup=launch" >&2
        exit 2
        ;;
esac
if ! { echo +memory > "$unit/cgroup.subtree_control" &&
    mkdir "$unit/workload" &&
    sh -c "$1" sh "$unit/workload" "$2" 1 tlmem-run &&
    echo "$$" > "$unit/workload/tlmem-run/cgroup.procs"; }; then
    echo "Linux memory limiting failed to establish its workload cgroup in $unit" >&2
    exit 2
fi
TYPELISP_LINUX_MEMORY_LIMIT_NODE=$unit/workload
export TYPELISP_LINUX_MEMORY_LIMIT_NODE
shift 2
exec "$@"'

# Move into leaf $1 of a nested node and exec the command, exporting node $2
# as the workload node unless it is empty. Nothing has run if it exits 2 with a
# diagnostic.
_linux_memory_limit_enter_program='echo "$$" > "$1/cgroup.procs" || {
    echo "Linux memory limiting failed to enter its nested cgroup $1" >&2
    exit 2
}
if [ -n "$2" ]; then
    TYPELISP_LINUX_MEMORY_LIMIT_NODE=$2
    export TYPELISP_LINUX_MEMORY_LIMIT_NODE
fi
shift 2
exec "$@"'

# The unit's main process waits outside the workload's OOM domain. Its private
# terminal destination and identity are arguments, never workload environment.
# A unit stop can kill this waiter while systemd-run --wait still returns 0;
# only a completed wait may publish the record that permits outer success.
_linux_memory_limit_wait_program='unset _tlmem_terminal _tlmem_owner _tlmem_status _tlmem_child
_tlmem_terminal=$1
_tlmem_owner=$2
shift 2
_tlmem_status=0
# POSIX asynchronous lists may replace fd 0 with /dev/null before applying
# their redirections (dash does). Save stdin before starting that list.
exec 3<&0
# An asynchronous list also ignores INT/QUIT, and dash 0.5.12 cannot reset
# them in a non-interactive subshell (`trap -` is a no-op there). GNU and
# uutils env reset the dispositions before exec on both dash versions.
(exec env --default-signal=INT,QUIT -- "$@") <&3 3<&- &
_tlmem_child=$!
wait "$_tlmem_child" || _tlmem_status=$?
printf "tlmem-terminal-v1 %s %s\n" "$_tlmem_owner" "$_tlmem_status" > "$_tlmem_terminal" || exit 2
exit "$_tlmem_status"'

linux_memory_limit_validate_bytes() {
    _linux_memory_limit_bytes=${1#"${1%%[!0]*}"}
    case "$_linux_memory_limit_bytes" in
        "" | *[!0-9]* | 0)
            echo "Linux memory limit must be a positive byte count: $1" >&2
            return 2
            ;;
    esac
    if ! [ "$_linux_memory_limit_bytes" -le 9223372036854775807 ] 2>/dev/null; then
        echo "Linux memory limit exceeds the signed 64-bit byte range: $1" >&2
        return 2
    fi
    if [ "${2:-0}" -eq 1 ] &&
        [ "$_linux_memory_limit_bytes" -gt "$((9223372036854775807 - 67108864))" ]; then
        echo "Linux memory limiting cannot reserve sampler headroom for $1 bytes" >&2
        return 2
    fi
}

# The cgroup v2 directory of the calling process, in
# _linux_memory_limit_cgroup. Shell builtins only, like the two readers below:
# they run in a cgroup where the kernel may just have OOM-killed a task.
linux_memory_limit_own_cgroup() {
    _linux_memory_limit_cgroup=
    while read -r _linux_memory_limit_line; do
        case $_linux_memory_limit_line in
            0::*) _linux_memory_limit_cgroup="/sys/fs/cgroup${_linux_memory_limit_line#0::}" ;;
        esac
    done < /proc/self/cgroup
    [ -n "$_linux_memory_limit_cgroup" ]
}

# The workload node that encloses a nested caller, in _linux_memory_limit_node:
# the parent of the caller's tlmem-run leaf, or empty at top level. Fails
# closed when an inherited TYPELISP_LINUX_MEMORY_LIMIT_NODE shows the caller
# belongs to a bounded workload whose leaf its cgroup no longer is.
linux_memory_limit_enclosing_node() {
    _linux_memory_limit_node=
    if linux_memory_limit_own_cgroup; then
        case $_linux_memory_limit_cgroup in
            */tlmem-run)
                _linux_memory_limit_node=${_linux_memory_limit_cgroup%/tlmem-run}
                return 0
                ;;
        esac
    fi
    [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_NODE:-}" ] || return 0
    echo "Linux memory limiting cannot nest inside bounded workload $TYPELISP_LINUX_MEMORY_LIMIT_NODE: this process runs in ${_linux_memory_limit_cgroup:-an unknown cgroup}, not in its tlmem-run leaf, and starting a separate unit would escape that cap" >&2
    return 2
}

linux_memory_limit_systemd_available() {
    linux_memory_limit_enclosing_node || return 1
    if [ -n "$_linux_memory_limit_node" ]; then
        # A nested call starts no unit. It needs an enclosing node that
        # gives its children the memory controller.
        [ -w "$_linux_memory_limit_node/cgroup.procs" ] || return 1
        read -r _linux_memory_limit_controllers \
            < "$_linux_memory_limit_node/cgroup.subtree_control" || return 1
        case " $_linux_memory_limit_controllers " in
            *" memory "*) return 0 ;;
        esac
        return 1
    fi
    command -v systemd-run >/dev/null 2>&1 || return 1
    command -v env >/dev/null 2>&1 || return 1
    command -v sed >/dev/null 2>&1 || return 1
    systemd-run \
        --user \
        --quiet \
        --wait \
        --pipe \
        --collect \
        --same-dir \
        --service-type=exec \
        --expand-environment=no \
        --property=MemoryAccounting=yes \
        --property=MemoryMax=67108864 \
        --property=MemorySwapMax=0 \
        --property=OOMPolicy=continue \
        --property=Delegate=memory \
        --property=DelegateSubgroup=launch \
        -- sh -c "$_linux_memory_limit_launch_program" sh \
        "$_linux_memory_limit_node_program" 67108864 true >/dev/null 2>&1
}

# The memory.peak of cgroup $1 in _linux_memory_limit_peak_read, or 0.
linux_memory_limit_read_peak() {
    _linux_memory_limit_peak_read=0
    if [ -r "$1/memory.peak" ]; then
        read -r _linux_memory_limit_peak_read < "$1/memory.peak" ||
            _linux_memory_limit_peak_read=0
    fi
    case "$_linux_memory_limit_peak_read" in
        "" | *[!0-9]*) _linux_memory_limit_peak_read=0 ;;
    esac
}

# The oom_kill count of cgroup $1, in _linux_memory_limit_oom_kills.
linux_memory_limit_read_oom_kills() {
    _linux_memory_limit_oom_kills=
    [ -r "$1/memory.events" ] || return 1
    while read -r _linux_memory_limit_key _linux_memory_limit_value; do
        if [ "$_linux_memory_limit_key" = oom_kill ]; then
            _linux_memory_limit_oom_kills=$_linux_memory_limit_value
        fi
    done < "$1/memory.events"
    [ -n "$_linux_memory_limit_oom_kills" ]
}

# Report an invocation's result: write its peak to the metrics file, if any,
# and return its status, or 137 after an OOM kill of its own processes.
# Arguments: status, OOM (0 or 1), the unit's or node's summary peak and its
# label, the workload node's memory.peak and oom_kill count, and the raw
# evidence that produced them.
linux_memory_limit_finish() {
    _linux_memory_limit_finish_status=$1
    _linux_memory_limit_oom=$2
    _linux_memory_limit_summary_bytes=$3
    _linux_memory_limit_summary_label=$4
    _linux_memory_limit_cgroup_bytes=$5
    _linux_memory_limit_cgroup_kills=$6
    _linux_memory_limit_evidence=$7
    case "$_linux_memory_limit_summary_bytes" in
        "" | *[!0-9]*) _linux_memory_limit_summary_bytes=0 ;;
    esac
    case "$_linux_memory_limit_cgroup_bytes" in
        "" | *[!0-9]*) _linux_memory_limit_cgroup_bytes=0 ;;
    esac
    case "$_linux_memory_limit_cgroup_kills" in
        "" | *[!0-9]*) _linux_memory_limit_cgroup_kills=0 ;;
    esac
    if [ "$_linux_memory_limit_cgroup_kills" -gt 0 ]; then
        _linux_memory_limit_oom=1
    fi
    _linux_memory_limit_sampled_bytes=0
    if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ] &&
        [ -s "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE" ]; then
        _linux_memory_limit_sampled_bytes=$(sed -n '1p' \
            "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE")
        case "$_linux_memory_limit_sampled_bytes" in
            "" | *[!0-9]*) _linux_memory_limit_sampled_bytes=0 ;;
        esac
    fi
    _linux_memory_limit_peak_bytes=$_linux_memory_limit_summary_bytes
    if [ "$_linux_memory_limit_sampled_bytes" -gt "$_linux_memory_limit_peak_bytes" ]; then
        _linux_memory_limit_peak_bytes=$_linux_memory_limit_sampled_bytes
    fi
    # After an OOM kill the recorded cgroup peak is the evidence the killed
    # sampler could not write. Name every source, so a short OOM peak shows
    # which one fell short.
    if [ "$_linux_memory_limit_oom" -eq 1 ]; then
        if [ "$_linux_memory_limit_cgroup_bytes" -gt "$_linux_memory_limit_peak_bytes" ]; then
            _linux_memory_limit_peak_bytes=$_linux_memory_limit_cgroup_bytes
        fi
        echo "[memory-limit] OOM peak sources: cgroup memory.peak $_linux_memory_limit_cgroup_bytes (oom_kill $_linux_memory_limit_cgroup_kills), $_linux_memory_limit_summary_label $_linux_memory_limit_summary_bytes, sampler $_linux_memory_limit_sampled_bytes; $_linux_memory_limit_evidence" >&2
    fi
    if [ "$_linux_memory_limit_oom" -eq 0 ] &&
        [ "$_linux_memory_limit_sampled" -eq 1 ] &&
        [ "$_linux_memory_limit_finish_status" -ne 124 ] &&
        [ "$_linux_memory_limit_finish_status" -ne 137 ]; then
        if ! IFS= read -r _linux_memory_limit_completion < "$_linux_memory_limit_sampler_result" ||
            [ "$_linux_memory_limit_completion" != "completed $_linux_memory_limit_finish_status" ]; then
            # The launcher's peak is not a measurement of a completed workload.
            echo "process-group sampler did not record workload completion" >&2
            _linux_memory_limit_peak_bytes=0
            _linux_memory_limit_terminal_invalid=1
            [ "$_linux_memory_limit_finish_status" -ne 0 ] || _linux_memory_limit_finish_status=2
        fi
    fi
    if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ]; then
        printf '%s\n' "$_linux_memory_limit_peak_bytes" \
            > "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE"
    fi
    if [ "$_linux_memory_limit_oom" -eq 1 ]; then
        LINUX_MEMORY_LIMIT_REASON=memory-limit
        return 137
    fi
    case $_linux_memory_limit_finish_status in
        124) LINUX_MEMORY_LIMIT_REASON=timeout ;;
        137) LINUX_MEMORY_LIMIT_REASON=memory-limit ;;
        *)
            LINUX_MEMORY_LIMIT_REASON=command-failure
            if [ "$_linux_memory_limit_terminal_invalid" -eq 1 ]; then
                LINUX_MEMORY_LIMIT_REASON=wrapper-failure
            elif [ "$_linux_memory_limit_finish_status" -eq 0 ]; then
                LINUX_MEMORY_LIMIT_REASON=success
            fi
            ;;
    esac
    return "$_linux_memory_limit_finish_status"
}

# Remove only fixed records below the fresh scratch root this invocation made.
linux_memory_limit_release_evidence() {
    case ${_linux_memory_limit_scratch:?} in
        "${_linux_memory_limit_scratch_parent:?}"/typelisp-memory-limit.??????) ;;
        *) echo "Linux memory limiting refused unowned evidence cleanup" >&2; return 2 ;;
    esac
    [ ! -L "$_linux_memory_limit_scratch" ] || return 2
    rm -f -- "${_linux_memory_limit_scratch:?}/terminal" \
        "${_linux_memory_limit_scratch:?}/systemd-stderr" \
        "${_linux_memory_limit_scratch:?}/cgroup-peak"
    rmdir -- "${_linux_memory_limit_scratch:?}"
}

# Completion needs one exact, invocation-owned terminal record. Known launcher
# failures retain their numeric status even if the waiter was killed, but an
# invalid record cannot classify as an ordinary workload failure.
linux_memory_limit_verify_terminal() {
    _linux_memory_limit_terminal_status=
    read -r _linux_memory_limit_terminal_magic _linux_memory_limit_terminal_owner \
        _linux_memory_limit_terminal_status _linux_memory_limit_terminal_extra \
        < "$_linux_memory_limit_scratch/terminal" || true
    case $_linux_memory_limit_terminal_status in
        0 | [1-9] | [1-9][0-9] | 1[0-9][0-9] | 2[0-4][0-9] | 25[0-5])
            if printf 'tlmem-terminal-v1 %s %s\n' \
                "${_linux_memory_limit_scratch##*/}" "$_linux_memory_limit_terminal_status" |
                cmp -s - "$_linux_memory_limit_scratch/terminal"; then
                if [ "$_linux_memory_limit_status" -eq 0 ] ||
                    [ "$_linux_memory_limit_status" -eq "$_linux_memory_limit_terminal_status" ]; then
                    _linux_memory_limit_status=$_linux_memory_limit_terminal_status
                    return 0
                fi
            fi
            ;;
    esac
    echo "Linux memory limiting missing, malformed or mismatched invocation terminal evidence; launcher status alone does not prove workload completion" >&2
    _linux_memory_limit_terminal_invalid=1
    [ "$_linux_memory_limit_status" -ne 0 ] || _linux_memory_limit_status=2
}

linux_memory_limit_run_systemd() {
    _linux_memory_limit_bytes=$1
    shift
    _linux_memory_limit_service_bytes=$_linux_memory_limit_bytes

    # A metrics destination belongs to this invocation, not to its workload.
    # The bounded runner's explicit sampler re-establishes its own destination
    # from an argument; ordinary nested helpers must choose a fresh one.
    set -- env -u TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE \
        -u TYPELISP_LINUX_MEMORY_LIMIT_CGROUP_PEAK_FILE \
        -u TYPELISP_LINUX_MEMORY_LIMIT_SAMPLER_RESULT "$@"
    if [ "$_linux_memory_limit_sampled" -eq 1 ]; then
        # The workload keeps its exact requested ceiling. The separate sampler
        # leaf has bounded headroom outside the workload's OOM domain.
        _linux_memory_limit_service_bytes=$((_linux_memory_limit_bytes + 67108864))
        _linux_memory_limit_subgroup=sampler
    else
        set -- sh -c "$_linux_memory_limit_launch_program" sh \
            "$_linux_memory_limit_node_program" "$_linux_memory_limit_bytes" "$@"
        _linux_memory_limit_subgroup=launch
    fi

    if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ] &&
        ! printf '' 2>/dev/null > "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE"; then
        echo "Linux memory limiting failed to create invocation peak evidence: $TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE" >&2
        return 2
    fi
    # Workload stderr can be large. Keep its capture on the caller's metrics
    # filesystem, as before: a tmpfs capture would consume the workload cap.
    # Without metrics stderr streams directly; only tiny private records use
    # TMPDIR on that route.
    if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ]; then
        _linux_memory_limit_scratch_parent=$(CDPATH= cd -- \
            "$(dirname -- "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE")" && pwd -P) || return 2
    else
        _linux_memory_limit_scratch_parent=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P) || return 2
    fi
    _linux_memory_limit_scratch=$(mktemp -d \
        "$_linux_memory_limit_scratch_parent/typelisp-memory-limit.XXXXXX") || {
        echo "Linux memory limiting failed to create invocation terminal evidence" >&2
        return 2
    }
    _linux_memory_limit_systemd_stderr="$_linux_memory_limit_scratch/systemd-stderr"
    _linux_memory_limit_cgroup_peak="$_linux_memory_limit_scratch/cgroup-peak"
    # Empty records exist before launch; neither old metrics nor another call's
    # record can stand in for this invocation's completed wait.
    if ! { printf '' > "$_linux_memory_limit_scratch/terminal" &&
        printf '' > "$_linux_memory_limit_systemd_stderr" &&
        printf '' > "$_linux_memory_limit_cgroup_peak"; }; then
        linux_memory_limit_release_evidence
        return 2
    fi
    set -- sh -c "$_linux_memory_limit_wait_program" sh \
        "$_linux_memory_limit_scratch/terminal" "${_linux_memory_limit_scratch##*/}" "$@"

    # Transient user services inherit the user manager's environment, not the
    # invoking gate's exports. Prepend one --setenv=name option per valid
    # environment name; omitting `=value` asks systemd-run to copy the exact
    # value from its own process environment without shell re-quoting it.
    # --expand-environment=no passes the command's arguments through as
    # given, exactly as a nested call runs them.
    set -- --expand-environment=no \
        --property=Delegate=memory \
        "--property=DelegateSubgroup=$_linux_memory_limit_subgroup" -- "$@"
    for _linux_memory_limit_env_name in $(env | sed -n \
        's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p'); do
        set -- "--setenv=$_linux_memory_limit_env_name" "$@"
    done

    [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ] || set -- --quiet "$@"

    # With --wait, systemd reports a post-run MemoryPeak. Some managers account
    # only the service launcher in that summary, while the service is not a
    # descendant that an outer wait4(2) measurement can cover. Preserve the
    # larger in-cgroup process-group sample when the bounded runner supplies
    # one; direct callers still get the systemd evidence.
    # An OOM kill at the workload node's limit takes the whole node, and with
    # it the sampler's view, and systemd's summary can lack the final peak
    # once the cgroup is gone. ExecStopPost runs in the unit's `.control`
    # subgroup after the kill and before systemd removes the cgroup, so it
    # records the workload node's exact memory.peak and the oom_kill count of
    # its own tlmem-run leaf. The leaf's count also catches an OOM kill that
    # ended the main process before systemd saw an OOM event, and it ignores a
    # nested node's own OOM, which the hierarchical count of `workload`
    # includes. The ':' prefix keeps systemd from expanding the script's
    # variables.
    # The hook writes labelled lines, and its own errors, so an OOM report can
    # show what it saw: `ran`, `cgroup PATH`, `kills N` and `peak N`.
    _linux_memory_limit_record_peak='{ echo ran; while read -r line; do case $line in 0::*) cgroup="/sys/fs/cgroup${line#0::}"; cgroup="${cgroup%/.control}/workload"; echo "cgroup $cgroup"; kills=0; while read -r key value; do if [ "$key" = oom_kill ]; then kills=$value; fi; done < "$cgroup/tlmem-run/memory.events"; echo "kills $kills"; read -r peak < "$cgroup/memory.peak" && echo "peak $peak" ;; esac; done < /proc/self/cgroup; } > "$TYPELISP_LINUX_MEMORY_LIMIT_CGROUP_PEAK_FILE" 2>&1 || true'
    _linux_memory_limit_status=0
    set -- env "TYPELISP_LINUX_MEMORY_LIMIT_CGROUP_PEAK_FILE=$_linux_memory_limit_cgroup_peak" \
        LC_ALL=C SYSTEMD_COLORS=0 systemd-run \
        --user \
        --wait \
        --pipe \
        --collect \
        --same-dir \
        --service-type=exec \
        --property=MemoryAccounting=yes \
        --property="MemoryMax=$_linux_memory_limit_service_bytes" \
        --property=MemorySwapMax=0 \
        --property=OOMPolicy=continue \
        --setenv=TYPELISP_LINUX_MEMORY_LIMIT_CGROUP_PEAK_FILE \
        "--property=ExecStopPost=:/bin/sh -c '$_linux_memory_limit_record_peak'" \
        "$@"
    if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ]; then
        "$@" 2> "$_linux_memory_limit_systemd_stderr" || _linux_memory_limit_status=$?
    else
        "$@" || _linux_memory_limit_status=$?
    fi
    cat "$_linux_memory_limit_systemd_stderr" >&2
    _linux_memory_limit_hook_bytes=0
    _linux_memory_limit_hook_kills=0
    if [ -s "$_linux_memory_limit_cgroup_peak" ]; then
        while read -r _linux_memory_limit_hook_key _linux_memory_limit_hook_value; do
            case "$_linux_memory_limit_hook_key" in
                peak) _linux_memory_limit_hook_bytes=$_linux_memory_limit_hook_value ;;
                kills) _linux_memory_limit_hook_kills=$_linux_memory_limit_hook_value ;;
            esac
        done < "$_linux_memory_limit_cgroup_peak"
    fi
    _linux_memory_limit_systemd_oom=0
    if grep -Eq 'result: oom-kill|result .oom-kill.' \
        "$_linux_memory_limit_systemd_stderr"; then
        _linux_memory_limit_systemd_oom=1
    fi
    _linux_memory_limit_summary=$(awk '
        /^[[:space:]]*Memory peak: / { raw = $3 }
        END {
            if (raw == "") exit 1
            suffix = substr(raw, length(raw), 1)
            if (suffix ~ /[0-9]/) {
                value = raw + 0
                factor = 1
            } else {
                value = substr(raw, 1, length(raw) - 1) + 0
                if (suffix == "B") factor = 1
                else if (suffix == "K") factor = 1024
                else if (suffix == "M") factor = 1024 * 1024
                else if (suffix == "G") factor = 1024 * 1024 * 1024
                else if (suffix == "T") factor = 1024 * 1024 * 1024 * 1024
                else exit 1
            }
            printf "%.0f\n", value * factor
        }
    ' "$_linux_memory_limit_systemd_stderr" 2>/dev/null || true)
    _linux_memory_limit_hook_text="stop-post hook: $(tr '\n' ' ' < "$_linux_memory_limit_cgroup_peak")"
    linux_memory_limit_verify_terminal
    if ! linux_memory_limit_release_evidence; then
        _linux_memory_limit_terminal_invalid=1
        [ "$_linux_memory_limit_status" -ne 0 ] || _linux_memory_limit_status=2
    fi
    linux_memory_limit_finish "$_linux_memory_limit_status" \
        "$_linux_memory_limit_systemd_oom" \
        "$_linux_memory_limit_summary" "systemd summary" \
        "$_linux_memory_limit_hook_bytes" "$_linux_memory_limit_hook_kills" \
        "$_linux_memory_limit_hook_text"
}

# Wait at most 10 seconds for a cgroup subtree to empty.
linux_memory_limit_wait_for_empty_node() {
    _linux_memory_limit_empty_attempt=0
    while [ "$_linux_memory_limit_empty_attempt" -lt 200 ]; do
        if [ -r "$1/cgroup.events" ]; then
            while read -r _linux_memory_limit_key _linux_memory_limit_value; do
                if [ "$_linux_memory_limit_key" = populated ] &&
                    [ "$_linux_memory_limit_value" = 0 ]; then
                    return 0
                fi
            done < "$1/cgroup.events"
        fi
        _linux_memory_limit_empty_attempt=$((_linux_memory_limit_empty_attempt + 1))
        sleep 0.05
    done
    return 1
}

# Kill everything left in nested node $2 of enclosing workload node $1, which
# this invocation created, wait until it is empty and remove it with every
# cgroup below it. Anything but a cgroup path without `.` or `..` components
# and a node name of the generated form tlmem-<pid>-<n> is refused.
linux_memory_limit_release_node() {
    _linux_memory_limit_release_owned=1
    case "${1:?}" in
        /sys/fs/cgroup/?*) ;;
        *) _linux_memory_limit_release_owned=0 ;;
    esac
    case "$1/" in
        */./* | */../*) _linux_memory_limit_release_owned=0 ;;
    esac
    case "${2:?}" in
        tlmem-[0-9]*-[0-9]*) ;;
        *) _linux_memory_limit_release_owned=0 ;;
    esac
    case "${2#tlmem-}" in
        *[!0-9-]* | *-*-*) _linux_memory_limit_release_owned=0 ;;
    esac
    if [ "$_linux_memory_limit_release_owned" -ne 1 ]; then
        echo "Linux memory limiting refused to release a cgroup it does not own: $1/$2" >&2
        return 1
    fi
    set -- "$1/$2"
    [ -d "$1" ] || return 0
    printf '1\n' > "$1/cgroup.kill" 2>/dev/null || true
    linux_memory_limit_wait_for_empty_node "$1" || true
    find "$1" -depth -type d -exec rmdir -- {} + 2>/dev/null || {
        echo "Linux memory limiting could not remove nested cgroup $1; its enclosing workload's teardown removes it" >&2
        return 1
    }
}

# A nested call: run the command in a new node beside the caller's tlmem-run
# leaf, inside workload node $_linux_memory_limit_node. The caller waits for
# it like any child process, so its streams, environment, working directory
# and status pass through unchanged.
linux_memory_limit_run_nested() {
    _linux_memory_limit_bytes=$1
    shift
    _linux_memory_limit_node_bytes=$_linux_memory_limit_bytes
    _linux_memory_limit_node_oom_group=1
    _linux_memory_limit_node_leaf=tlmem-run
    if [ "$_linux_memory_limit_sampled" -eq 1 ]; then
        # The sampled shape of a top-level unit: a sampler leaf with bounded
        # headroom beside the workload node the sampler creates.
        _linux_memory_limit_node_bytes=$((_linux_memory_limit_bytes + 67108864))
        _linux_memory_limit_node_oom_group=0
        _linux_memory_limit_node_leaf=sampler
    fi
    # printf, not the special builtin `:`, whose redirection error would end
    # a POSIX shell instead of failing this call closed.
    if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ] &&
        ! printf '' 2>/dev/null > "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE"; then
        echo "Linux memory limiting failed to create invocation peak evidence: $TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE" >&2
        return 2
    fi

    # The caller's own process ID keeps concurrent callers apart, including
    # subshells that share $$; the count separates its successive calls.
    _linux_memory_limit_owner_pid=$(exec sh -c 'echo "$PPID"')
    _linux_memory_limit_attempt=0
    while :; do
        _linux_memory_limit_node_count=$((_linux_memory_limit_node_count + 1))
        _linux_memory_limit_nested_name="tlmem-$_linux_memory_limit_owner_pid-$_linux_memory_limit_node_count"
        _linux_memory_limit_nested="$_linux_memory_limit_node/$_linux_memory_limit_nested_name"
        if mkdir "$_linux_memory_limit_nested" 2>/dev/null; then
            break
        fi
        _linux_memory_limit_attempt=$((_linux_memory_limit_attempt + 1))
        if [ ! -d "$_linux_memory_limit_nested" ] ||
            [ "$_linux_memory_limit_attempt" -ge 64 ]; then
            echo "Linux memory limiting failed to create a nested cgroup in $_linux_memory_limit_node" >&2
            return 2
        fi
    done
    if ! sh -c "$_linux_memory_limit_node_program" sh "$_linux_memory_limit_nested" \
        "$_linux_memory_limit_node_bytes" "$_linux_memory_limit_node_oom_group" \
        "$_linux_memory_limit_node_leaf"; then
        echo "Linux memory limiting failed to configure nested cgroup $_linux_memory_limit_nested" >&2
        linux_memory_limit_release_node "$_linux_memory_limit_node" \
            "$_linux_memory_limit_nested_name" || true
        return 2
    fi

    _linux_memory_limit_workload=$_linux_memory_limit_nested
    _linux_memory_limit_node_env=$_linux_memory_limit_nested
    if [ "$_linux_memory_limit_sampled" -eq 1 ]; then
        _linux_memory_limit_workload="$_linux_memory_limit_nested/workload"
        _linux_memory_limit_node_env=
    fi
    _linux_memory_limit_status=0
    sh -c "$_linux_memory_limit_enter_program" sh \
        "$_linux_memory_limit_nested/$_linux_memory_limit_node_leaf" \
        "$_linux_memory_limit_node_env" \
        env -u TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE \
        -u TYPELISP_LINUX_MEMORY_LIMIT_CGROUP_PEAK_FILE \
        -u TYPELISP_LINUX_MEMORY_LIMIT_SAMPLER_RESULT "$@" ||
        _linux_memory_limit_status=$?

    linux_memory_limit_read_oom_kills "$_linux_memory_limit_workload/tlmem-run" ||
        _linux_memory_limit_oom_kills=0
    linux_memory_limit_read_peak "$_linux_memory_limit_workload"
    _linux_memory_limit_workload_peak=$_linux_memory_limit_peak_read
    linux_memory_limit_read_peak "$_linux_memory_limit_nested"
    _linux_memory_limit_nested_peak=$_linux_memory_limit_peak_read
    linux_memory_limit_release_node "$_linux_memory_limit_node" \
        "$_linux_memory_limit_nested_name" || true
    linux_memory_limit_finish "$_linux_memory_limit_status" 0 \
        "$_linux_memory_limit_nested_peak" "node memory.peak" \
        "$_linux_memory_limit_workload_peak" "$_linux_memory_limit_oom_kills" \
        "nested node: $_linux_memory_limit_nested"
}

linux_memory_limit_select_backend() {
    if [ -n "$LINUX_MEMORY_LIMIT_BACKEND" ]; then
        return 0
    fi
    if ! linux_memory_limit_systemd_available; then
        echo "Linux memory limiting requires a usable user systemd manager (systemd-run --user with MemoryMax and delegated memory, systemd 254 or newer) or an enclosing bounded workload" >&2
        return 1
    fi
    LINUX_MEMORY_LIMIT_BACKEND=systemd-user-cgroup
}

# The larger of the sampled peak and cgroup $1's memory.peak, in bytes, into
# the metrics file, after an OOM kill in that cgroup.
linux_memory_limit_record_oom_peak() {
    linux_memory_limit_read_peak "$1"
    _linux_memory_limit_oom_peak_bytes=$((_linux_memory_limit_peak_rss * 1024))
    if [ "$_linux_memory_limit_peak_read" -gt "$_linux_memory_limit_oom_peak_bytes" ]; then
        _linux_memory_limit_oom_peak_bytes=$_linux_memory_limit_peak_read
    fi
    if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ]; then
        printf '%s\n' "$_linux_memory_limit_oom_peak_bytes" \
            > "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE"
    fi
}

# Current memory charge of cgroup $1 in KiB (rounded up), in
# _linux_memory_limit_current_kib, or 0 if unavailable.
linux_memory_limit_read_current_kib() {
    _linux_memory_limit_current_kib=0
    _linux_memory_limit_current_bytes=0
    if [ -n "${1:-}" ] && [ -r "$1/memory.current" ]; then
        read -r _linux_memory_limit_current_bytes < "$1/memory.current" ||
            _linux_memory_limit_current_bytes=0
    fi
    case "$_linux_memory_limit_current_bytes" in
        "" | *[!0-9]* | 0) _linux_memory_limit_current_kib=0 ;;
        *) _linux_memory_limit_current_kib=$(((_linux_memory_limit_current_bytes + 1023) / 1024)) ;;
    esac
}

# Current memory.max of cgroup $1 in KiB (rounded up), in
# _linux_memory_limit_max_kib, or 0 if unbounded or unavailable.
linux_memory_limit_read_max_kib() {
    _linux_memory_limit_max_kib=0
    _linux_memory_limit_max_bytes=
    if [ -n "${1:-}" ] && [ -r "$1/memory.max" ]; then
        read -r _linux_memory_limit_max_bytes < "$1/memory.max" ||
            _linux_memory_limit_max_bytes=
    fi
    case "$_linux_memory_limit_max_bytes" in
        "" | *[!0-9]* | 0) _linux_memory_limit_max_kib=0 ;;
        *) _linux_memory_limit_max_kib=$(((_linux_memory_limit_max_bytes + 1023) / 1024)) ;;
    esac
}

linux_memory_limit_init_page_kib() {
    [ -z "$_linux_memory_limit_page_kib" ] || return 0
    _linux_memory_limit_pagesize=$(getconf PAGESIZE 2>/dev/null || printf '4096\n')
    case "$_linux_memory_limit_pagesize" in
        "" | *[!0-9]* | 0) _linux_memory_limit_pagesize=4096 ;;
    esac
    _linux_memory_limit_page_kib=$((_linux_memory_limit_pagesize / 1024))
    [ "$_linux_memory_limit_page_kib" -gt 0 ] || _linux_memory_limit_page_kib=4
}

# Parse /proc/$1/stat using shell builtins only. Sets:
#   _linux_memory_limit_proc_state, _linux_memory_limit_proc_ppid,
#   _linux_memory_limit_proc_pgrp, _linux_memory_limit_proc_flags.
linux_memory_limit_read_proc_stat() {
    _linux_memory_limit_proc_state=
    _linux_memory_limit_proc_ppid=
    _linux_memory_limit_proc_pgrp=
    _linux_memory_limit_proc_flags=
    [ -r "/proc/$1/stat" ] || return 1
    _linux_memory_limit_stat_line=
    while IFS= read -r _linux_memory_limit_stat_part; do
        if [ -n "$_linux_memory_limit_stat_line" ]; then
            _linux_memory_limit_stat_line="$_linux_memory_limit_stat_line $_linux_memory_limit_stat_part"
        else
            _linux_memory_limit_stat_line=$_linux_memory_limit_stat_part
        fi
        case $_linux_memory_limit_stat_line in
            *") "*) break ;;
        esac
    done < "/proc/$1/stat" 2>/dev/null || return 1
    case $_linux_memory_limit_stat_line in
        *") "*) ;;
        *) return 1 ;;
    esac
    _linux_memory_limit_stat_after=${_linux_memory_limit_stat_line##*') '}
    case $_linux_memory_limit_stat_after in
        "" | *[!0-9A-Za-z' '-]*) return 1 ;;
    esac
    _linux_memory_limit_had_ifs=0
    if [ "${IFS+set}" = set ]; then
        _linux_memory_limit_had_ifs=1
        _linux_memory_limit_saved_ifs=$IFS
    fi
    IFS=' '
    # shellcheck disable=SC2086 # validated ASCII/digit/space-only stat tail
    set -- $_linux_memory_limit_stat_after
    if [ "$_linux_memory_limit_had_ifs" -eq 1 ]; then
        IFS=$_linux_memory_limit_saved_ifs
    else
        unset IFS
    fi
    [ "$#" -ge 7 ] || return 1
    _linux_memory_limit_proc_state=$1
    _linux_memory_limit_proc_ppid=$2
    _linux_memory_limit_proc_pgrp=$3
    _linux_memory_limit_proc_flags=$7
}

# Return 0 if cgroup.procs file $2 contains a live (non-zombie) PID in process
# group $1.
linux_memory_limit_procs_file_has_group() {
    _linux_memory_limit_pf_group=$1
    [ -r "$2" ] || return 1
    while read -r _linux_memory_limit_pf_pid; do
        [ -n "$_linux_memory_limit_pf_pid" ] || continue
        if linux_memory_limit_read_proc_stat "$_linux_memory_limit_pf_pid" &&
            [ "$_linux_memory_limit_proc_pgrp" = "$_linux_memory_limit_pf_group" ] &&
            [ "$_linux_memory_limit_proc_state" != Z ] &&
            [ "$_linux_memory_limit_proc_state" != X ]; then
            return 0
        fi
    done < "$2" 2>/dev/null || return 1
    return 1
}

# Return 0 if cgroup subtree $2 contains any live (non-zombie) PID in process
# group $1. Fast-paths tlmem-run/cgroup.procs before walking subdirectories.
linux_memory_limit_cgroup_has_group() {
    _linux_memory_limit_chg_group=$1
    _linux_memory_limit_chg_root=$2
    if linux_memory_limit_procs_file_has_group \
        "$_linux_memory_limit_chg_group" "$_linux_memory_limit_chg_root/tlmem-run/cgroup.procs"; then
        return 0
    fi
    if linux_memory_limit_procs_file_has_group \
        "$_linux_memory_limit_chg_group" "$_linux_memory_limit_chg_root/cgroup.procs"; then
        return 0
    fi
    set --
    for _linux_memory_limit_chg_sub in "$_linux_memory_limit_chg_root"/*; do
        [ -d "$_linux_memory_limit_chg_sub" ] || continue
        set -- "$@" "$_linux_memory_limit_chg_sub"
    done
    while [ "$#" -gt 0 ]; do
        _linux_memory_limit_chg_dir=$1
        shift
        if linux_memory_limit_procs_file_has_group \
            "$_linux_memory_limit_chg_group" "$_linux_memory_limit_chg_dir/cgroup.procs"; then
            return 0
        fi
        for _linux_memory_limit_chg_sub in "$_linux_memory_limit_chg_dir"/*; do
            [ -d "$_linux_memory_limit_chg_sub" ] || continue
            set -- "$@" "$_linux_memory_limit_chg_sub"
        done
    done
    return 1
}

# Return 0 if any thread of PID $1 is blocked in vfork wait.
linux_memory_limit_pid_in_vfork_wait() {
    for _linux_memory_limit_task in "/proc/$1/task"/*; do
        [ -d "$_linux_memory_limit_task" ] || continue
        _linux_memory_limit_tstat=
        while IFS= read -r _linux_memory_limit_tpart; do
            if [ -n "$_linux_memory_limit_tstat" ]; then
                _linux_memory_limit_tstat="$_linux_memory_limit_tstat $_linux_memory_limit_tpart"
            else
                _linux_memory_limit_tstat=$_linux_memory_limit_tpart
            fi
            case $_linux_memory_limit_tstat in
                *") "*) break ;;
            esac
        done < "$_linux_memory_limit_task/stat" 2>/dev/null || continue
        case $_linux_memory_limit_tstat in
            *") "*) ;;
            *) continue ;;
        esac
        _linux_memory_limit_tafter=${_linux_memory_limit_tstat##*') '}
        case $_linux_memory_limit_tafter in
            'D '*) ;;
            *) continue ;;
        esac
        _linux_memory_limit_twchan=
        read -r _linux_memory_limit_twchan < "$_linux_memory_limit_task/wchan" 2>/dev/null || continue
        case $_linux_memory_limit_twchan in
            wait_for_vfork_done | kernel_clone | _do_fork | do_fork | do_vfork)
                return 0
                ;;
        esac
    done
    return 1
}

# Compute deduplicated process-group RSS in KiB from workload-subtree
# cgroup.procs and /proc/<pid>/statm (no host-wide ps). Sets
# _linux_memory_limit_statm_kib (0 if no live process in group).
linux_memory_limit_cgroup_statm_rss_kib() {
    _linux_memory_limit_sr_group=$1
    _linux_memory_limit_sr_root=$2
    _linux_memory_limit_sr_cgroup_kib=$3
    _linux_memory_limit_statm_kib=0
    linux_memory_limit_init_page_kib
    _linux_memory_limit_sr_seen=' '
    _linux_memory_limit_sr_entries=
    _linux_memory_limit_sr_count=0

    set -- "$_linux_memory_limit_sr_root"
    while [ "$#" -gt 0 ]; do
        _linux_memory_limit_sr_dir=$1
        shift
        if [ -r "$_linux_memory_limit_sr_dir/cgroup.procs" ]; then
            while read -r _linux_memory_limit_sr_pid; do
                [ -n "$_linux_memory_limit_sr_pid" ] || continue
                case "$_linux_memory_limit_sr_seen" in
                    *" $_linux_memory_limit_sr_pid "*) continue ;;
                esac
                linux_memory_limit_read_proc_stat "$_linux_memory_limit_sr_pid" || continue
                [ "$_linux_memory_limit_proc_pgrp" = "$_linux_memory_limit_sr_group" ] || continue
                [ "$_linux_memory_limit_proc_state" != Z ] &&
                    [ "$_linux_memory_limit_proc_state" != X ] || continue
                _linux_memory_limit_sr_res=0
                if [ -r "/proc/$_linux_memory_limit_sr_pid/statm" ]; then
                    read -r _linux_memory_limit_sr_vm _linux_memory_limit_sr_res \
                        _linux_memory_limit_sr_rest \
                        < "/proc/$_linux_memory_limit_sr_pid/statm" 2>/dev/null || continue
                else
                    continue
                fi
                case "$_linux_memory_limit_sr_res" in
                    "" | *[!0-9]*) continue ;;
                esac
                _linux_memory_limit_sr_seen="${_linux_memory_limit_sr_seen}${_linux_memory_limit_sr_pid} "
                _linux_memory_limit_sr_rss=$((_linux_memory_limit_sr_res * _linux_memory_limit_page_kib))
                _linux_memory_limit_sr_forknoexec=$(((_linux_memory_limit_proc_flags / 64) % 2))
                _linux_memory_limit_sr_entries="${_linux_memory_limit_sr_entries}${_linux_memory_limit_sr_pid}:${_linux_memory_limit_proc_ppid}:${_linux_memory_limit_sr_rss}:${_linux_memory_limit_sr_forknoexec} "
                _linux_memory_limit_sr_count=$((_linux_memory_limit_sr_count + 1))
            done < "$_linux_memory_limit_sr_dir/cgroup.procs" 2>/dev/null || true
        fi
        for _linux_memory_limit_sr_sub in "$_linux_memory_limit_sr_dir"/*; do
            [ -d "$_linux_memory_limit_sr_sub" ] || continue
            set -- "$@" "$_linux_memory_limit_sr_sub"
        done
    done

    [ "$_linux_memory_limit_sr_count" -gt 0 ] || return 0

    _linux_memory_limit_sr_base=0
    _linux_memory_limit_sr_overlap=0
    _linux_memory_limit_sr_had_ifs=0
    if [ "${IFS+set}" = set ]; then
        _linux_memory_limit_sr_had_ifs=1
        _linux_memory_limit_sr_saved_ifs=$IFS
    fi
    IFS=' '
    for _linux_memory_limit_sr_entry in $_linux_memory_limit_sr_entries; do
        _linux_memory_limit_sr_rest=${_linux_memory_limit_sr_entry#*:}
        _linux_memory_limit_sr_ppid=${_linux_memory_limit_sr_rest%%:*}
        _linux_memory_limit_sr_rest=${_linux_memory_limit_sr_rest#*:}
        _linux_memory_limit_sr_rss=${_linux_memory_limit_sr_rest%%:*}
        _linux_memory_limit_sr_forknoexec=${_linux_memory_limit_sr_rest#*:}
        if [ "$_linux_memory_limit_sr_forknoexec" -eq 1 ]; then
            case "$_linux_memory_limit_sr_seen" in
                *" $_linux_memory_limit_sr_ppid "*)
                    if linux_memory_limit_pid_in_vfork_wait "$_linux_memory_limit_sr_ppid"; then
                        continue
                    fi
                    _linux_memory_limit_sr_overlap=$((_linux_memory_limit_sr_overlap + _linux_memory_limit_sr_rss))
                    continue
                    ;;
            esac
        fi
        _linux_memory_limit_sr_base=$((_linux_memory_limit_sr_base + _linux_memory_limit_sr_rss))
    done
    if [ "$_linux_memory_limit_sr_had_ifs" -eq 1 ]; then
        IFS=$_linux_memory_limit_sr_saved_ifs
    else
        unset IFS
    fi

    _linux_memory_limit_statm_kib=$((_linux_memory_limit_sr_base + _linux_memory_limit_sr_overlap))
    if [ "$_linux_memory_limit_sr_overlap" -gt 0 ] &&
        [ "$_linux_memory_limit_sr_cgroup_kib" -gt 0 ]; then
        _linux_memory_limit_sr_capped=$_linux_memory_limit_sr_base
        if [ "$_linux_memory_limit_sr_cgroup_kib" -gt "$_linux_memory_limit_sr_capped" ]; then
            _linux_memory_limit_sr_capped=$_linux_memory_limit_sr_cgroup_kib
        fi
        if [ "$_linux_memory_limit_statm_kib" -gt "$_linux_memory_limit_sr_capped" ]; then
            _linux_memory_limit_statm_kib=$_linux_memory_limit_sr_capped
        fi
    fi
}

# Sample a process group's memory in KiB from its cgroup v2 subtree
# (memory.current + workload-subtree cgroup.procs, using /proc/<pid>/statm
# only when memory.current is 0 or exceeds memory.max). Never invokes ps.
# Sets _linux_memory_limit_rss_kib.
linux_memory_limit_cgroup_group_rss_kib() {
    _linux_memory_limit_cg_group=$1
    _linux_memory_limit_cg_dir=$2
    _linux_memory_limit_rss_kib=0
    [ -r "$_linux_memory_limit_cg_dir/memory.current" ] &&
        [ -r "$_linux_memory_limit_cg_dir/cgroup.procs" ] || return 1
    linux_memory_limit_read_current_kib "$_linux_memory_limit_cg_dir"
    linux_memory_limit_read_max_kib "$_linux_memory_limit_cg_dir"
    if [ "$_linux_memory_limit_current_kib" -gt 0 ] &&
        { [ "$_linux_memory_limit_max_kib" -eq 0 ] ||
            [ "$_linux_memory_limit_current_kib" -le "$_linux_memory_limit_max_kib" ]; }; then
        if linux_memory_limit_cgroup_has_group \
            "$_linux_memory_limit_cg_group" "$_linux_memory_limit_cg_dir"; then
            _linux_memory_limit_rss_kib=$_linux_memory_limit_current_kib
        fi
        return 0
    fi
    linux_memory_limit_cgroup_statm_rss_kib \
        "$_linux_memory_limit_cg_group" "$_linux_memory_limit_cg_dir" \
        "$_linux_memory_limit_current_kib"
    if [ "$_linux_memory_limit_statm_kib" -eq 0 ]; then
        _linux_memory_limit_rss_kib=0
        return 0
    fi
    if [ "$_linux_memory_limit_max_kib" -gt 0 ] &&
        [ "$_linux_memory_limit_current_kib" -gt "$_linux_memory_limit_max_kib" ] &&
        [ "$_linux_memory_limit_statm_kib" -le "$_linux_memory_limit_max_kib" ]; then
        # memory.current briefly exceeded memory.max from reclaimable page
        # cache while resident process RSS stayed within the cap.
        _linux_memory_limit_rss_kib=$_linux_memory_limit_max_kib
    else
        _linux_memory_limit_rss_kib=$_linux_memory_limit_statm_kib
    fi
}

linux_memory_limit_read_process_group_rss_kib() {
    _linux_memory_limit_group=$1
    _linux_memory_limit_cgroup_dir=${2:-}
    if [ -n "$_linux_memory_limit_cgroup_dir" ] &&
        [ -e "$_linux_memory_limit_cgroup_dir/cgroup.procs" ]; then
        linux_memory_limit_cgroup_group_rss_kib \
            "$_linux_memory_limit_group" "$_linux_memory_limit_cgroup_dir"
        return $?
    fi
    linux_memory_limit_read_current_kib "$_linux_memory_limit_cgroup_dir"
    # Non-cgroup fallback: deduplicate threads (-L -> one RSS per PID) and
    # exclude vfork() / clone(CLONE_VFORK|CLONE_VM) children sharing their
    # parent's mm_struct: a vfork parent blocks in state D in
    # kernel_clone/wait_for_vfork_done while the child still carries
    # PF_FORKNOEXEC (ps flag bit 1) before execve or _exit. For any remaining
    # pre-exec child (such as a PID-order race or clean COW fork), cap the
    # shared overlap by cgroup v2 memory.current when active so shared memory
    # is never double-counted while distinct processes and dirty-COW
    # allocations still enforce the cap.
    _linux_memory_limit_rss_kib=$(ps -eL -o pid= -o ppid= -o pgid= -o rss= -o s= -o f= -o wchan:32= | awk \
        -v group="$_linux_memory_limit_group" \
        -v cgroup_kib="$_linux_memory_limit_current_kib" '
            $3 == group {
                pid = $1
                if (!(pid in seen)) {
                    seen[pid] = 1
                    ppid[pid] = $2
                    rss[pid] = $4 + 0
                    flags[pid] = $6
                }
                if ($5 == "D" && $7 ~ /^(wait_for_vfork_done|kernel_clone|_do_fork|do_fork|do_vfork)$/) {
                    vfork_parent[pid] = 1
                }
            }
            END {
                base = 0
                overlap = 0
                for (pid in seen) {
                    p = ppid[pid]
                    if ((p in seen) && (flags[pid] ~ /[13579bdfBDF]$/)) {
                        if (p in vfork_parent) {
                            continue
                        }
                        overlap += rss[pid]
                        continue
                    }
                    base += rss[pid]
                }
                total = base + overlap
                if (overlap > 0 && cgroup_kib > 0) {
                    capped = base
                    if (cgroup_kib > capped) {
                        capped = cgroup_kib
                    }
                    if (total > capped) {
                        total = capped
                    }
                }
                print total + 0
            }
        ') || return 1
}

linux_memory_limit_process_group_rss_kib() {
    linux_memory_limit_read_process_group_rss_kib "$@" || return $?
    printf '%s\n' "$_linux_memory_limit_rss_kib"
}

linux_memory_limit_release_gate() {
    case ${_linux_memory_limit_gate_dir:?} in
        "${_linux_memory_limit_gate_parent:?}"/typelisp-memory-sampler.??????) ;;
        *) echo "process-group sampler refused unowned launch gate cleanup" >&2; return 2 ;;
    esac
    [ ! -L "$_linux_memory_limit_gate_dir" ] || return 2
    rm -f -- "${_linux_memory_limit_gate_dir:?}/start"
    rmdir -- "${_linux_memory_limit_gate_dir:?}"
}

# Terminate the entire workload cgroup. With the gate still closed, the
# launcher may not have reached the cgroup yet. Bound both cleanup waits.
linux_memory_limit_cleanup_failed_sample() {
    if [ "${1:-}" = gated ]; then
        kill -KILL "$_linux_memory_limit_pid" 2>/dev/null || true
    fi
    if ! printf '1\n' > "$_linux_memory_limit_workload/cgroup.kill" ||
        ! linux_memory_limit_wait_for_empty_node "$_linux_memory_limit_workload"; then
        echo "process-group sampler could not empty $_linux_memory_limit_workload; backend teardown will retry" >&2
    fi
    _linux_memory_limit_reap_attempt=0
    while kill -0 "$_linux_memory_limit_pid" 2>/dev/null; do
        if linux_memory_limit_read_proc_stat "$_linux_memory_limit_pid"; then
            case $_linux_memory_limit_proc_state in Z | X) break ;; esac
        fi
        if [ "$_linux_memory_limit_reap_attempt" -ge 100 ]; then
            echo "process-group sampler could not reap workload PID $_linux_memory_limit_pid within 5 seconds" >&2
            return 1
        fi
        _linux_memory_limit_reap_attempt=$((_linux_memory_limit_reap_attempt + 1))
        sleep 0.05
    done
    wait "$_linux_memory_limit_pid" 2>/dev/null || true
}

linux_memory_limit_wait_for_process_group() {
    _linux_memory_limit_isolation_ms=0
    while :; do
        _linux_memory_limit_pgid=
        if linux_memory_limit_read_proc_stat "$_linux_memory_limit_pid"; then
            _linux_memory_limit_pgid=$_linux_memory_limit_proc_pgrp
        fi
        _linux_memory_limit_isolation_ms=$(awk \
            -v start="$1" \
            'NR == 1 { printf "%.0f\n", ($1 - start) * 1000 }' /proc/uptime) || return 1
        if [ -z "$_linux_memory_limit_pgid" ] ||
            [ "$_linux_memory_limit_pgid" -eq "$_linux_memory_limit_pid" ]; then
            return 0
        fi
        [ "$_linux_memory_limit_isolation_ms" -lt 5000 ] || return 1
        # setsid can still be waiting to run on a busy host. Keep user code
        # gated and use elapsed monotonic time rather than a short retry count.
        sleep 0.01
    done
}

linux_memory_limit_open_gate() {
    if ! linux_memory_limit_wait_for_process_group "$1"; then
        echo "process-group sampler failed to isolate command process group after ${_linux_memory_limit_isolation_ms} ms (limit 5000 ms)" >&2
        return 1
    fi
    if [ -z "$_linux_memory_limit_pgid" ]; then
        echo "process-group sampler lost its launcher before opening the gate" >&2
        return 2
    fi
    echo "process-group sampler isolated command process group after ${_linux_memory_limit_isolation_ms} ms" >&2

    _linux_memory_limit_sample_attempt=0
    _linux_memory_limit_rss=0
    while [ "$_linux_memory_limit_rss" -eq 0 ] \
        && [ "$_linux_memory_limit_sample_attempt" -lt 100 ]; do
        linux_memory_limit_read_process_group_rss_kib \
            "$_linux_memory_limit_pid" "$_linux_memory_limit_workload" || {
                echo "process-group sampler failed to read initial process memory" >&2
                return 2
            }
        _linux_memory_limit_rss=$_linux_memory_limit_rss_kib
        if [ "$_linux_memory_limit_rss" -eq 0 ]; then
            if ! linux_memory_limit_read_proc_stat "$_linux_memory_limit_pid" ||
                [ "$_linux_memory_limit_proc_state" = Z ] ||
                [ "$_linux_memory_limit_proc_state" = X ]; then
                break
            fi
            sleep 0.01
        fi
        _linux_memory_limit_sample_attempt=$((_linux_memory_limit_sample_attempt + 1))
    done
    if [ "$_linux_memory_limit_rss" -eq 0 ]; then
        echo "process-group sampler failed to establish initial memory measurement" >&2
        return 2
    fi
    _linux_memory_limit_peak_rss=$_linux_memory_limit_rss
    if [ "$_linux_memory_limit_rss" -gt "$_linux_memory_limit_kib" ]; then
        echo "memory limit exceeded before command launch: aggregate RSS ${_linux_memory_limit_rss} KiB > ${_linux_memory_limit_kib} KiB (process-group sampler)" >&2
        if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ]; then
            printf '%s\n' "$((_linux_memory_limit_peak_rss * 1024))" \
                > "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE"
        fi
        return 137
    fi
    if ! printf '' > "$_linux_memory_limit_gate"; then
        echo "process-group sampler failed to open launch gate" >&2
        return 2
    fi
}

linux_memory_limit_sample_process_group() {
    _linux_memory_limit_sampler_failed=1
    _linux_memory_limit_measure_status=0
    linux_memory_limit_sample_workload "$@" || _linux_memory_limit_measure_status=$?
    case $_linux_memory_limit_measure_status in
        124 | 137) return "$_linux_memory_limit_measure_status" ;;
    esac
    if [ "$_linux_memory_limit_sampler_failed" -eq 0 ] &&
        [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_SAMPLER_RESULT:-}" ]; then
        printf 'completed %s\n' "$_linux_memory_limit_measure_status" \
            > "$TYPELISP_LINUX_MEMORY_LIMIT_SAMPLER_RESULT" || return 2
    fi
    return "$_linux_memory_limit_measure_status"
}

linux_memory_limit_sample_workload() {
    linux_memory_limit_validate_bytes "$1" 1 || return $?
    shift
    _linux_memory_limit_kib=$(((_linux_memory_limit_bytes + 1023) / 1024))
    _linux_memory_limit_poll=${TYPELISP_LINUX_MEMORY_LIMIT_POLL_SECONDS:-}
    _linux_memory_limit_poll_ticks=0
    _linux_memory_limit_peak_rss=0

    # Domain controllers require an empty inner node. The sampler (and
    # timeout) start in their own leaf, placed there by systemd or by a
    # nested call before this code runs, so enabling memory and capping the
    # workload node beside it never exposes user code unbounded.
    linux_memory_limit_own_cgroup || {
        echo "process-group sampler requires delegated cgroup v2 memory" >&2
        return 2
    }
    case $_linux_memory_limit_cgroup in
        */sampler) _linux_memory_limit_parent=${_linux_memory_limit_cgroup%/sampler} ;;
        *)
            echo "process-group sampler requires systemd DelegateSubgroup=sampler" >&2
            return 2
            ;;
    esac
    # The workload node holds the requested command's leaf and every nested
    # call it makes. The sampler watches the leaf's own OOM kills: an OOM at
    # the node's limit kills the whole node, leaf included, while a nested
    # call's OOM at its own limit leaves the leaf running.
    _linux_memory_limit_workload="$_linux_memory_limit_parent/workload"
    _linux_memory_limit_leaf="$_linux_memory_limit_workload/tlmem-run"
    if ! {
        printf '+memory\n' > "$_linux_memory_limit_parent/cgroup.subtree_control" &&
        printf '67108864\n' > "$_linux_memory_limit_cgroup/memory.max" &&
        mkdir "$_linux_memory_limit_workload" &&
        sh -c "$_linux_memory_limit_node_program" sh "$_linux_memory_limit_workload" \
            "$_linux_memory_limit_bytes" 1 tlmem-run &&
        [ -w "$_linux_memory_limit_workload/cgroup.kill" ]
    }; then
        echo "process-group sampler requires writable delegated cgroup v2 memory and cgroup.kill" >&2
        return 2
    fi
    linux_memory_limit_read_oom_kills "$_linux_memory_limit_leaf" || {
        echo "process-group sampler cannot read its cgroup's memory.events" >&2
        return 1
    }
    _linux_memory_limit_oom_kills_before=$_linux_memory_limit_oom_kills

    # Keep the requested command behind a filesystem gate. The waiting shell
    # gives the parent time to verify the new process group and take a positive
    # RSS sample before any user code can execute, including commands which
    # would otherwise finish between fork and the first sample.
    _linux_memory_limit_gate_parent=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P) || return 2
    _linux_memory_limit_gate_dir=$(mktemp -d \
        "$_linux_memory_limit_gate_parent/typelisp-memory-sampler.XXXXXX") || {
        echo "process-group sampler failed to create launch gate" >&2
        return 1
    }
    _linux_memory_limit_gate="$_linux_memory_limit_gate_dir/start"
    _linux_memory_limit_isolation_start=$(awk 'NR == 1 { print $1 }' /proc/uptime) || {
        linux_memory_limit_release_gate || true
        echo "process-group sampler cannot read monotonic launch time" >&2
        return 1
    }
    setsid sh -c '
        gate=$1
        leaf=$2
        node=$3
        shift 3
        printf "%s\n" "$$" > "$leaf/cgroup.procs" || {
            echo "process-group sampler failed to place workload in delegated cgroup" >&2
            exit 2
        }
        while [ ! -e "$gate" ]; do sleep 0.01; done
        unset TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE TYPELISP_LINUX_MEMORY_LIMIT_SAMPLER_RESULT
        TYPELISP_LINUX_MEMORY_LIMIT_NODE=$node
        export TYPELISP_LINUX_MEMORY_LIMIT_NODE
        exec "$@"
    ' sh "$_linux_memory_limit_gate" "$_linux_memory_limit_leaf" \
        "$_linux_memory_limit_workload" "$@" &
    _linux_memory_limit_pid=$!
    _linux_memory_limit_gate_status=0
    linux_memory_limit_open_gate "$_linux_memory_limit_isolation_start" ||
        _linux_memory_limit_gate_status=$?
    if [ "$_linux_memory_limit_gate_status" -ne 0 ]; then
        linux_memory_limit_cleanup_failed_sample gated || true
        linux_memory_limit_release_gate || true
        if linux_memory_limit_read_oom_kills "$_linux_memory_limit_leaf" &&
            [ "$_linux_memory_limit_oom_kills" -gt "$_linux_memory_limit_oom_kills_before" ]; then
            linux_memory_limit_record_oom_peak "$_linux_memory_limit_workload"
            _linux_memory_limit_gate_status=137
        fi
        if [ "$_linux_memory_limit_gate_status" -eq 137 ]; then
            _linux_memory_limit_sampler_failed=0
        fi
        return "$_linux_memory_limit_gate_status"
    fi
    _linux_memory_limit_rss_excess_pending=0
    _linux_memory_limit_sample_failed=0

    while :; do
        if linux_memory_limit_read_oom_kills "$_linux_memory_limit_leaf" &&
            [ "$_linux_memory_limit_oom_kills" -gt "$_linux_memory_limit_oom_kills_before" ]; then
            printf '1\n' > "$_linux_memory_limit_workload/cgroup.kill"
            wait "$_linux_memory_limit_pid" 2>/dev/null || true
            linux_memory_limit_release_gate || true
            linux_memory_limit_record_oom_peak "$_linux_memory_limit_workload"
            _linux_memory_limit_sampler_failed=0
            return 137
        fi
        if [ "$_linux_memory_limit_rss_excess_pending" -gt 0 ]; then
            echo "memory limit exceeded: aggregate RSS $_linux_memory_limit_rss_excess_pending KiB > ${_linux_memory_limit_kib} KiB (process-group sampler)" >&2
            kill -TERM "-$_linux_memory_limit_pid" 2>/dev/null || true
            sleep 0.1
            kill -KILL "-$_linux_memory_limit_pid" 2>/dev/null || true
            # Nested wrapper calls and detached descendants run in their own
            # process groups; the workload's termination covers them too.
            printf '1\n' > "$_linux_memory_limit_workload/cgroup.kill" 2>/dev/null || true
            wait "$_linux_memory_limit_pid" 2>/dev/null || true
            linux_memory_limit_release_gate || true
            if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ]; then
                printf '%s\n' "$((_linux_memory_limit_peak_rss * 1024))" \
                    > "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE"
            fi
            _linux_memory_limit_sampler_failed=0
            return 137
        fi
        linux_memory_limit_read_process_group_rss_kib \
            "$_linux_memory_limit_pid" "$_linux_memory_limit_workload" || {
                _linux_memory_limit_sample_failed=1
                echo "process-group sampler failed to read process memory after launch in $_linux_memory_limit_workload; inspect cgroup v2 memory.current and cgroup.procs access" >&2
                linux_memory_limit_cleanup_failed_sample || true
                break
            }
        _linux_memory_limit_rss=$_linux_memory_limit_rss_kib
        if [ "$_linux_memory_limit_rss" -eq 0 ]; then
            break
        fi
        if [ "$_linux_memory_limit_rss" -gt "$_linux_memory_limit_peak_rss" ]; then
            _linux_memory_limit_peak_rss=$_linux_memory_limit_rss
        fi
        if [ "$_linux_memory_limit_rss" -gt "$_linux_memory_limit_kib" ]; then
            # The exact workload cap remains active during one bounded OOM
            # recheck. A known RSS breach needs no further memory samples.
            _linux_memory_limit_rss_excess_pending=$_linux_memory_limit_rss
            sleep 0.05
            continue
        fi
        if [ -n "$_linux_memory_limit_poll" ]; then
            sleep "$_linux_memory_limit_poll"
        else
            _linux_memory_limit_poll_ticks=$((_linux_memory_limit_poll_ticks + 1))
            if [ "$_linux_memory_limit_poll_ticks" -le 4 ]; then
                sleep 0.05
            elif [ "$_linux_memory_limit_poll_ticks" -le 10 ]; then
                sleep 0.1
            else
                sleep 0.2
            fi
        fi
    done

    if [ "$_linux_memory_limit_sample_failed" -eq 0 ]; then
        _linux_memory_limit_status=0
        wait "$_linux_memory_limit_pid" || _linux_memory_limit_status=$?
    fi
    linux_memory_limit_release_gate || true
    # The group can empty between two polls because of an OOM kill.
    if linux_memory_limit_read_oom_kills "$_linux_memory_limit_leaf" &&
        [ "$_linux_memory_limit_oom_kills" -gt "$_linux_memory_limit_oom_kills_before" ]; then
        printf '1\n' > "$_linux_memory_limit_workload/cgroup.kill"
        linux_memory_limit_record_oom_peak "$_linux_memory_limit_workload"
        _linux_memory_limit_sampler_failed=0
        return 137
    fi
    [ "$_linux_memory_limit_sample_failed" -eq 0 ] || return 2
    # The process-group samples count nested library calls, which stay in
    # the caller's group, but miss nested wrapper calls, whose samplers start
    # their own groups; the workload node's memory.peak is the measured peak
    # of the complete subtree.
    linux_memory_limit_read_peak "$_linux_memory_limit_workload"
    _linux_memory_limit_final_peak=$((_linux_memory_limit_peak_rss * 1024))
    if [ "$_linux_memory_limit_peak_read" -gt "$_linux_memory_limit_final_peak" ]; then
        _linux_memory_limit_final_peak=$_linux_memory_limit_peak_read
    fi
    if [ -n "${TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE:-}" ]; then
        printf '%s\n' "$_linux_memory_limit_final_peak" \
            > "$TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE"
    fi
    _linux_memory_limit_sampler_failed=0
    return "$_linux_memory_limit_status"
}

linux_memory_limit_run() {
    LINUX_MEMORY_LIMIT_REASON=wrapper-failure
    _linux_memory_limit_terminal_invalid=0
    if [ "$#" -lt 2 ]; then
        echo "usage: linux_memory_limit_run <bytes> <command> [arg ...]" >&2
        return 2
    fi
    linux_memory_limit_validate_bytes "$1" "$_linux_memory_limit_sampled" || return $?
    shift
    linux_memory_limit_enclosing_node || return 2
    if [ -n "$_linux_memory_limit_node" ]; then
        linux_memory_limit_run_nested "$_linux_memory_limit_bytes" "$@"
        return $?
    fi
    linux_memory_limit_select_backend || return $?

    linux_memory_limit_run_systemd "$_linux_memory_limit_bytes" "$@"
}

# linux_memory_limit_run for a command that runs
# linux_memory_limit_sample_process_group (run-memory-bounded.sh
# --linux-rss-measure). Delegation isolates the capped workload node from the
# sampler. OOMPolicy=continue, which every unit uses, keeps systemd from
# terminating the sampler when the workload OOMs; the sampler records the
# workload's peak and kills it.
linux_memory_limit_run_sampled() {
    LINUX_MEMORY_LIMIT_REASON=wrapper-failure
    if [ "$#" -lt 2 ]; then
        linux_memory_limit_run "$@"
        return $?
    fi
    _linux_memory_limit_sampler_result_parent=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P) || return 2
    # The sampler confirms workload completion even when peak reporting is disabled.
    _linux_memory_limit_sampler_result=$(mktemp \
        "$_linux_memory_limit_sampler_result_parent/typelisp-memory-sampler-result.XXXXXX") || {
        echo "Linux memory limiting failed to create sampler result evidence" >&2
        return 2
    }
    _linux_memory_limit_sampled=1
    _linux_memory_limit_sampled_status=0
    _linux_memory_limit_sampled_bytes_arg=$1
    shift
    linux_memory_limit_run "$_linux_memory_limit_sampled_bytes_arg" \
        env "TYPELISP_LINUX_MEMORY_LIMIT_SAMPLER_RESULT=$_linux_memory_limit_sampler_result" \
        "$@" || _linux_memory_limit_sampled_status=$?
    _linux_memory_limit_sampled=0
    rm -f -- "$_linux_memory_limit_sampler_result"
    return "$_linux_memory_limit_sampled_status"
}
