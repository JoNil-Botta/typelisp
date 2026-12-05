#!/usr/bin/env sh
set -eu

# Cross-host fail-closed process-tree memory cap with a stable report.
#
# Linux requires the user-systemd cgroup backend of lib-linux-memory-limit.sh
# (MemoryMax with swap disabled). Its delegated workload node retains the exact
# requested cap; a separate sampler leaf has 64 MiB of bounded headroom. The
# sampler provides the observed process-tree peak, plus a monotonic wall clock.
# A run started from inside another bounded workload nests in that workload's
# cgroup, so every enclosing cap also bounds it (see the library). Windows
# delegates to the suspended-start Job Object wrapper, whose jobs nest inside
# an enclosing job. A missing enforcement/measurement backend is a wrapper
# failure, never an unbounded fallback.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

usage() {
    cat >&2 <<'EOF'
usage: scripts/run-memory-bounded.sh --limit-mib N --report PATH [--timeout-seconds N] [--working-directory DIR] -- COMMAND [ARG ...]

Exit codes: wrapped status; 124 timeout; 137 memory limit; 2 wrapper/setup failure.
EOF
}

if [ "${1:-}" = --linux-rss-measure ]; then
    shift
    limit_bytes=$1
    metrics_file=$2
    shift 2
    . "$ROOT/scripts/lib-linux-memory-limit.sh"
    TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE=$metrics_file
    export TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE
    measure_status=0
    linux_memory_limit_sample_process_group "$limit_bytes" "$@" || measure_status=$?
    exit "$measure_status"
fi

limit_mib=
timeout_seconds=0
report=
working_directory=$PWD
while [ "$#" -gt 0 ]; do
    case "$1" in
        --limit-mib)
            [ "$#" -ge 2 ] || { usage; exit 2; }
            limit_mib=$2
            shift 2
            ;;
        --timeout-seconds)
            [ "$#" -ge 2 ] || { usage; exit 2; }
            timeout_seconds=$2
            shift 2
            ;;
        --report)
            [ "$#" -ge 2 ] || { usage; exit 2; }
            report=$2
            shift 2
            ;;
        --working-directory)
            [ "$#" -ge 2 ] || { usage; exit 2; }
            working_directory=$2
            shift 2
            ;;
        --)
            shift
            break
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            usage
            exit 2
            ;;
    esac
done

limit_mib_input=$limit_mib
limit_mib=${limit_mib#"${limit_mib%%[!0]*}"}
case "$limit_mib" in
    "" | *[!0-9]* | 0)
        echo "bounded-run limit must be a positive decimal MiB count: $limit_mib_input" >&2
        exit 2
        ;;
esac
case "$timeout_seconds" in
    "" | *[!0-9]*)
        echo "bounded-run timeout must be zero or a positive second count: $timeout_seconds" >&2
        exit 2
        ;;
esac
[ -n "$report" ] || {
    echo "bounded-run report path is required" >&2
    exit 2
}
[ "$#" -gt 0 ] || {
    echo "bounded-run command is required" >&2
    exit 2
}
[ -d "$working_directory" ] || {
    echo "bounded-run working directory does not exist: $working_directory" >&2
    exit 2
}

case "$(uname -s)" in
    Linux*) host=linux ;;
    MINGW* | MSYS* | CYGWIN*) host=windows ;;
    *)
        echo "bounded-run unsupported host: $(uname -s)" >&2
        exit 2
        ;;
esac

bytes_per_mib=1048576
if [ "$host" = linux ]; then
    max_limit_mib=$(((9223372036854775807 - 67108864) / bytes_per_mib))
    limit_bound="signed 64-bit byte limit with 64 MiB sampler headroom"
else
    # The PowerShell backend parses -LimitMiB as a signed 32-bit integer.
    max_limit_mib=2147483647
    limit_bound="Windows Job Object backend's signed 32-bit MiB limit"
fi
if ! [ "$limit_mib" -le "$max_limit_mib" ] 2>/dev/null; then
    echo "bounded-run limit exceeds the $limit_bound (maximum $max_limit_mib MiB): $limit_mib_input" >&2
    exit 2
fi
limit_bytes=$((limit_mib * bytes_per_mib))

case "$report" in
    /* | [A-Za-z]:[/\\]*) ;;
    *) report="$PWD/$report" ;;
esac
mkdir -p "$(dirname -- "$report")"
rm -f "$report"

write_wrapper_failure_report() {
    _failure_backend=$1
    cat > "$report" <<EOF
schema_version=1
host=$host
backend=$_failure_backend
reason=wrapper-failure
exit_code=${2:-2}
limit_bytes=$limit_bytes
peak_memory_bytes=0
wall_ms=0
EOF
}

if [ "$host" = windows ]; then
    if command -v powershell.exe >/dev/null 2>&1; then
        ps=powershell.exe
    elif command -v pwsh >/dev/null 2>&1; then
        ps=pwsh
    else
        echo "bounded-run Windows Job Object backend requires PowerShell" >&2
        write_wrapper_failure_report job-object
        exit 2
    fi
    # PowerShell's CreateProcess call needs a native executable path. MSYS does
    # not reliably rewrite the first wrapped-command argument after `--`.
    # Convert only that executable; bash/compiler arguments intentionally keep
    # their caller-visible spelling.
    case "$1" in
        /*)
            if command -v cygpath >/dev/null 2>&1; then
                command_exe=$(cygpath -w "$1")
                shift
                set -- "$command_exe" "$@"
            fi
            ;;
    esac
    set +e
    "$ps" -NoProfile -ExecutionPolicy Bypass \
        -File "$ROOT/scripts/run-bounded-process.ps1" \
        -LimitMiB "$limit_mib" \
        -TimeoutSeconds "$timeout_seconds" \
        -ReportPath "$report" \
        -WorkingDirectory "$working_directory" \
        -- "$@"
    status=$?
    set -e
    [ -s "$report" ] || {
        echo "bounded-run Windows backend wrote no report: $report" >&2
        exit 2
    }
    exit "$status"
fi

case "$1" in
    */*) command_available=$([ -x "$1" ] && printf yes || true) ;;
    *) command_available=$(command -v "$1" >/dev/null 2>&1 && printf yes || true) ;;
esac
if [ "$command_available" != yes ]; then
    echo "bounded-run command is unavailable: $1" >&2
    write_wrapper_failure_report unavailable
    exit 2
fi

if [ "$timeout_seconds" -gt 0 ]; then
    command -v timeout >/dev/null 2>&1 || {
        echo "bounded-run Linux timeout requires GNU timeout" >&2
        write_wrapper_failure_report unavailable
        exit 2
    }
fi

linux_wall_now_ms() {
    if [ -r /proc/uptime ] && command -v awk >/dev/null 2>&1; then
        _wall_now=$(awk 'NR == 1 { printf "%.0f\n", $1 * 1000 }' /proc/uptime) \
            || return 1
        case "$_wall_now" in
            '' | *[!0-9]*) return 1 ;;
            *) printf '%s\n' "$_wall_now"; return 0 ;;
        esac
    fi
    command -v date >/dev/null 2>&1 || return 1
    _wall_now=$(date +%s%3N 2>/dev/null || true)
    case "$_wall_now" in
        '' | *[!0-9]*)
            _wall_seconds=$(date +%s 2>/dev/null || true)
            case "$_wall_seconds" in
                '' | *[!0-9]*) return 1 ;;
                *) printf '%s000\n' "$_wall_seconds" ;;
            esac
            ;;
        *) printf '%s\n' "$_wall_now" ;;
    esac
}

start_wall_ms=$(linux_wall_now_ms) || {
    echo "bounded-run Linux wall-time measurement is unavailable" >&2
    write_wrapper_failure_report unavailable
    exit 2
}

. "$ROOT/scripts/lib-linux-memory-limit.sh"
LINUX_MEMORY_LIMIT_BACKEND=
if ! linux_memory_limit_select_backend; then
    write_wrapper_failure_report unavailable
    exit 2
fi
backend=$LINUX_MEMORY_LIMIT_BACKEND
export LINUX_MEMORY_LIMIT_BACKEND
metrics_file="$report.memory"
rm -f "$report.time" "$metrics_file"
trap 'rm -f -- "$metrics_file"' 0

# Keep the library's result reason in this process: exit 2 alone cannot tell a
# real workload failure from invalid completion evidence. Metrics still belong
# to this wrapper, and only the explicit sampler receives their destination.
TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE=$metrics_file
export TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE
set -- "$ROOT/scripts/run-memory-bounded.sh" --linux-rss-measure \
    "$limit_bytes" "$metrics_file" "$@"
if [ "$timeout_seconds" -gt 0 ]; then
    set -- timeout --signal=TERM --kill-after=5s "$timeout_seconds" "$@"
fi
cd "$working_directory" || {
    write_wrapper_failure_report "$backend"
    exit 2
}
status=0
linux_memory_limit_run_sampled "$limit_bytes" "$@" || status=$?
reason=$LINUX_MEMORY_LIMIT_REASON
if [ "$reason" = wrapper-failure ]; then
    write_wrapper_failure_report "$backend" "$status"
    exit "$status"
fi

end_wall_ms=$(linux_wall_now_ms) || {
    echo "bounded-run Linux wall-time measurement disappeared" >&2
    write_wrapper_failure_report "$backend"
    exit 2
}
if [ "$end_wall_ms" -lt "$start_wall_ms" ]; then
    echo "bounded-run Linux monotonic wall clock moved backwards" >&2
    write_wrapper_failure_report "$backend"
    exit 2
fi
wall_ms=$((end_wall_ms - start_wall_ms))
if [ -s "$metrics_file" ]; then
    measured_peak=$(sed -n '1p' "$metrics_file")
    case "$measured_peak" in
        "" | *[!0-9]* | 0)
            echo "bounded-run Linux memory backend produced malformed peak evidence" >&2
            write_wrapper_failure_report "$backend"
            exit 2
            ;;
    esac
    peak_memory_bytes=$measured_peak
else
    echo "bounded-run Linux memory backend wrote no peak evidence" >&2
    write_wrapper_failure_report "$backend"
    exit 2
fi

if [ "$status" -eq 124 ]; then
    echo "[bounded] timeout after ${timeout_seconds}s; terminated complete process tree" >&2
elif [ "$status" -eq 137 ]; then
    echo "[bounded] memory limit exceeded under $backend (cap ${limit_bytes} bytes)" >&2
fi

cat > "$report" <<EOF
schema_version=1
host=linux
backend=$backend
reason=$reason
exit_code=$status
limit_bytes=$limit_bytes
peak_memory_bytes=$peak_memory_bytes
wall_ms=$wall_ms
EOF
echo "[bounded] reason=$reason exit=$status peak_memory_bytes=$peak_memory_bytes cap_bytes=$limit_bytes wall_ms=$wall_ms backend=$backend" >&2
exit "$status"
