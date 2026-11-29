#!/usr/bin/env sh

# Shared opt-in hardware counter measurement for the two Cachegrind harnesses.
# Native samples run the same executables and check against Cachegrind outputs.

BENCH_CYCLES_EVENTS='cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u,L1-icache-load-misses:u'

# bench_cycles_parse EXPECTED_CSV STAT_FILE...
#   Validate one or more `perf stat --no-big-num -x ';'` files against
#   EXPECTED_CSV. Requires 100% scheduled coverage (zero multiplexing), exact
#   single occurrence per event, > 0 for cycles:u/instructions:u, and >= 0 for
#   branch/miss counts. Prints counts tab-separated in EXPECTED_CSV order.
bench_cycles_parse() {
    _bcp_expected=$1
    shift
    [ "$#" -gt 0 ] || return 1
    LC_ALL=C awk -F ';' -v expected="$_bcp_expected" '
        BEGIN {
            n = split(expected, order, ",")
            if (n == 0) exit 1
            for (i = 1; i <= n; i++) {
                if (order[i] == "" || (order[i] in want)) exit 1
                want[order[i]] = 1
            }
            positive["cycles:u"] = 1
            positive["instructions:u"] = 1
        }
        /^#/ || /^[[:space:]]*$/ { next }
        {
            ev = $3
            if (!(ev in want) || ++seen[ev] != 1) {
                invalid = 1
                next
            }
            if ($1 !~ /^[0-9]+$/) {
                invalid = 1
                next
            }
            if ((ev in positive) && ($1 + 0 <= 0)) {
                invalid = 1
                next
            }
            if ($5 !~ /^[0-9]+([.][0-9]+)?$/ || $5 + 0 != 100) {
                invalid = 1
                next
            }
            val[ev] = $1
        }
        END {
            if (invalid) exit 1
            for (i = 1; i <= n; i++) {
                if (seen[order[i]] != 1) exit 1
            }
            for (i = 1; i <= n; i++) {
                printf "%s%s", (i == 1 ? "" : "\t"), val[order[i]]
            }
            printf "\n"
        }
    ' "$@"
}

bench_cycles_stat() {
    _bcs_file=$1
    _bcs_events=$2
    shift 2
    env -i LC_ALL=C "$BENCH_PERF" stat --no-big-num -x ';' -o "$_bcs_file" -e "$_bcs_events" -- "$@"
}

bench_cycles_probe_plan() {
    _bcpp_prefix=$1
    _bcpp_plan=$2
    shift 2
    _bcpp_rem=$_bcpp_plan
    _bcpp_gi=0
    while [ -n "$_bcpp_rem" ]; do
        case "$_bcpp_rem" in
            *\;*)
                _bcpp_grp=${_bcpp_rem%%\;*}
                _bcpp_rem=${_bcpp_rem#*\;}
                ;;
            *)
                _bcpp_grp=$_bcpp_rem
                _bcpp_rem=
                ;;
        esac
        _bcpp_gi=$((_bcpp_gi + 1))
        _bcpp_stat="$_bcpp_prefix.g$_bcpp_gi.stat"
        _bcpp_err="$_bcpp_prefix.g$_bcpp_gi.stderr"
        rm -f "$_bcpp_stat" "$_bcpp_err"
        if ! bench_cycles_stat "$_bcpp_stat" "$_bcpp_grp" "$@" >/dev/null 2>"$_bcpp_err" ||
           ! bench_cycles_parse "$_bcpp_grp" "$_bcpp_stat" >/dev/null; then
            BENCH_CYCLES_LAST_PROBE="$_bcpp_stat"
            BENCH_CYCLES_LAST_ERR="$_bcpp_err"
            return 1
        fi
    done
    _bcpp_i=1
    set --
    while [ "$_bcpp_i" -le "$_bcpp_gi" ]; do
        set -- "$@" "$_bcpp_prefix.g$_bcpp_i.stat"
        _bcpp_i=$((_bcpp_i + 1))
    done
    bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$@" >/dev/null
}

# Probe 6-in-1 first, then fall back to un-multiplexed split groups
# (5+1, 3+3, 2+2+2, 1x6), keeping cycles:u and instructions:u together
# whenever >=2 PMCs are free.
bench_cycles_select_groups() {
    _bcsg_prefix=$1
    shift
    BENCH_CYCLES_GROUPS=
    BENCH_CYCLES_LAST_PROBE=
    BENCH_CYCLES_LAST_ERR=
    _bcsg_idx=0
    for _bcsg_plan in \
        'cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u,L1-icache-load-misses:u' \
        'cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u;L1-icache-load-misses:u' \
        'cycles:u,instructions:u,L1-dcache-load-misses:u;branches:u,branch-misses:u,L1-icache-load-misses:u' \
        'cycles:u,instructions:u;branches:u,branch-misses:u;L1-dcache-load-misses:u,L1-icache-load-misses:u' \
        'cycles:u;instructions:u;branches:u;branch-misses:u;L1-dcache-load-misses:u;L1-icache-load-misses:u'
    do
        _bcsg_idx=$((_bcsg_idx + 1))
        if bench_cycles_probe_plan "$_bcsg_prefix.p$_bcsg_idx" "$_bcsg_plan" "$@"; then
            BENCH_CYCLES_GROUPS=$_bcsg_plan
            return 0
        fi
    done
    return 1
}

bench_cycles_init() {
    BENCH_PERF=$(command -v perf) || fail "--cycles requires Linux perf"
    case "$CYCLE_RUNS" in
        '' | *[!0-9]*) fail "--cycle-runs requires a positive integer" ;;
    esac
    [ "$CYCLE_RUNS" -gt 0 ] || fail "--cycle-runs requires a positive integer"
    _bci_probe="$WORKDIR/logs/cycles-probe"
    if ! bench_cycles_select_groups "$_bci_probe" /bin/true; then
        [ -z "${BENCH_CYCLES_LAST_PROBE:-}" ] || [ ! -f "$BENCH_CYCLES_LAST_PROBE" ] ||
            cat "$BENCH_CYCLES_LAST_PROBE" >&2
        [ -z "${BENCH_CYCLES_LAST_ERR:-}" ] || [ ! -s "$BENCH_CYCLES_LAST_ERR" ] ||
            cat "$BENCH_CYCLES_LAST_ERR" >&2
        fail "perf stat could not count $BENCH_CYCLES_EVENTS with full counter coverage"
    fi
    {
        printf 'key\tvalue\n'
        printf 'perf\t%s\n' "$("$BENCH_PERF" --version)"
        printf 'events\t%s\n' "$BENCH_CYCLES_EVENTS"
        printf 'counter_groups\t%s\n' "$BENCH_CYCLES_GROUPS"
        printf 'scope\twhole process, user mode\n'
        printf 'runs\t%s\n' "$CYCLE_RUNS"
        printf 'cpu_model\t%s\n' "$(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1)"
        awk '/^Cpus_allowed_list:/ {print "cpu_affinity\t" $2}' /proc/self/status
        printf 'kernel\t%s\n' "$(uname -r)"
    } > "$WORKDIR/cycle-metadata.tsv"
    printf 'benchmark\tmode\timplementation\trun\tcycles\tinstructions\tbranches\tbranch_misses\tl1d_misses\tl1i_misses\n' \
        > "$WORKDIR/cycle-runs.tsv"
    printf 'benchmark\tmode\timplementation\tmedian_cycles\tmin_cycles\tmax_cycles\truns\tmedian_instructions\tmedian_branches\tmedian_branch_misses\tmedian_l1d_misses\tmedian_l1i_misses\tipc\tbranch_miss_pct\n' \
        > "$WORKDIR/cycle-summary.tsv"
}

# Run native samples against the Cachegrind status, stdout and stderr.
bench_cycles_measure() (
    benchmark=$1 mode=$2 implementation=$3 expected_status=$4
    expected_stdout=$5 expected_stderr=$6
    shift 6
    [ -n "${BENCH_CYCLES_GROUPS:-}" ] || fail "bench_cycles_init must run before bench_cycles_measure"
    label="$benchmark/$mode/$implementation"
    log="$WORKDIR/logs/$(bench_safe_name "$label")"
    samples="$log.cycles"
    : > "$samples"
    run=1
    while [ "$run" -le "$CYCLE_RUNS" ]; do
        rem=$BENCH_CYCLES_GROUPS
        gi=0
        while [ -n "$rem" ]; do
            case "$rem" in
                *\;*)
                    group=${rem%%\;*}
                    rem=${rem#*\;}
                    ;;
                *)
                    group=$rem
                    rem=
                    ;;
            esac
            gi=$((gi + 1))
            stat="$log.$run.g$gi.stat"
            out="$log.$run.g$gi.native.stdout"
            err="$log.$run.g$gi.native.stderr"
            status=0
            bench_cycles_stat "$stat" "$group" "$@" > "$out" 2> "$err" || status=$?
            if ! bench_cycles_parse "$group" "$stat" >/dev/null; then
                [ ! -f "$stat" ] || cat "$stat" >&2
                bench_show_logs "$out" "$err"
                fail "missing or multiplexed perf counters ($group) for $label run $run"
            fi
            if [ "$status" -ne "$expected_status" ] ||
               ! cmp -s "$expected_stdout" "$out" ||
               ! cmp -s "$expected_stderr" "$err"; then
                bench_show_logs "$out" "$err"
                fail "native output or exit status differs from Cachegrind for $label run $run (group $gi)"
            fi
        done
        counts=$(
            i=1
            set --
            while [ "$i" -le "$gi" ]; do
                set -- "$@" "$log.$run.g$i.stat"
                i=$((i + 1))
            done
            bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$@"
        ) || fail "failed to merge perf counter groups for $label run $run"
        printf '%s\n' "$counts" >> "$samples"
        printf '%s\t%s\t%s\t%s\t%s\n' "$benchmark" "$mode" "$implementation" "$run" "$counts" \
            >> "$WORKDIR/cycle-runs.tsv"
        run=$((run + 1))
    done
    LC_ALL=C awk -F '\t' -v benchmark="$benchmark" -v mode="$mode" \
        -v implementation="$implementation" '
        function sort_and_median(arr, n,    i, j, tmp) {
            for (i = 2; i <= n; i++) {
                tmp = arr[i]
                j = i - 1
                while (j >= 1 && arr[j] > tmp) {
                    arr[j + 1] = arr[j]
                    j--
                }
                arr[j + 1] = tmp
            }
            return (arr[int((n + 1) / 2)] + arr[int((n + 2) / 2)]) / 2
        }
        {
            cyc[NR] = $1 + 0
            ins[NR] = $2 + 0
            br[NR]  = $3 + 0
            brm[NR] = $4 + 0
            l1d[NR] = $5 + 0
            l1i[NR] = $6 + 0
        }
        END {
            if (NR == 0) exit 1
            m_cyc = sprintf("%.0f", sort_and_median(cyc, NR)) + 0
            m_ins = sprintf("%.0f", sort_and_median(ins, NR)) + 0
            m_br  = sprintf("%.0f", sort_and_median(br, NR)) + 0
            m_brm = sprintf("%.0f", sort_and_median(brm, NR)) + 0
            m_l1d = sprintf("%.0f", sort_and_median(l1d, NR)) + 0
            m_l1i = sprintf("%.0f", sort_and_median(l1i, NR)) + 0
            ipc = sprintf("%.4f", m_ins / m_cyc)
            br_pct = (m_br > 0) ? sprintf("%.4f", 100.0 * m_brm / m_br) : "n/a"
            printf "%s\t%s\t%s\t%.0f\t%.0f\t%.0f\t%d\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%s\t%s\n", \
                benchmark, mode, implementation, \
                m_cyc, cyc[1], cyc[NR], NR, \
                m_ins, m_br, m_brm, m_l1d, m_l1i, ipc, br_pct
        }
    ' "$samples" >> "$WORKDIR/cycle-summary.tsv"
)

# Cachegrind has already checked case coverage and parity. An SPMD case
# unsupported by TypeLisp has a clang measurement but no paired ratio.
bench_cycles_report() {
    _bcr_cases=$1
    LC_ALL=C awk -F '\t' -v OFS="$(printf '\t')" '
        function signed_int(v) {
            if (v == 0) return "+0"
            return sprintf("%+.0f", v)
        }
        function signed_float4(v,    s) {
            s = sprintf("%+.4f", v)
            if (s == "-0.0000") s = "+0.0000"
            return s
        }
        function miss_ratio(tl_v, ref_v) {
            if (ref_v + 0 == 0) return "n/a"
            return sprintf("%.6f", (tl_v + 0.0) / (ref_v + 0.0))
        }
        BEGIN {
            print "benchmark", "mode", "reference", \
                "typelisp_cycles", "reference_cycles", "ratio_x", \
                "typelisp_instructions", "reference_instructions", "instructions_ratio_x", \
                "typelisp_ipc", "reference_ipc", "ipc_delta", \
                "typelisp_branch_miss_pct", "reference_branch_miss_pct", \
                "typelisp_branch_misses", "reference_branch_misses", \
                "branch_misses_delta", "branch_misses_ratio_x", \
                "typelisp_l1d_misses", "reference_l1d_misses", \
                "l1d_misses_delta", "l1d_misses_ratio_x", \
                "typelisp_l1i_misses", "reference_l1i_misses", \
                "l1i_misses_delta", "l1i_misses_ratio_x"
        }
        FNR == 1 { next }
        NR == FNR {
            if ($3 == "typelisp") {
                tl_cyc[$1, $2] = $4
                tl_ins[$1, $2] = $8
                tl_brm[$1, $2] = $10
                tl_l1d[$1, $2] = $11
                tl_l1i[$1, $2] = $12
                tl_brp[$1, $2] = $14
            }
            next
        }
        $3 != "typelisp" && ($1, $2) in tl_cyc {
            t_cyc = tl_cyc[$1, $2] + 0; r_cyc = $4 + 0
            t_ins = tl_ins[$1, $2] + 0; r_ins = $8 + 0
            t_brm = tl_brm[$1, $2] + 0; r_brm = $10 + 0
            t_l1d = tl_l1d[$1, $2] + 0; r_l1d = $11 + 0
            t_l1i = tl_l1i[$1, $2] + 0; r_l1i = $12 + 0
            t_ipc = t_ins / t_cyc
            r_ipc = r_ins / r_cyc
            printf "%s\t%s\t%s\t%.0f\t%.0f\t%.6f\t%.0f\t%.0f\t%.6f\t%.4f\t%.4f\t%s\t%s\t%s\t%.0f\t%.0f\t%s\t%s\t%.0f\t%.0f\t%s\t%s\t%.0f\t%.0f\t%s\t%s\n", \
                $1, $2, $3, \
                t_cyc, r_cyc, t_cyc / r_cyc, \
                t_ins, r_ins, t_ins / r_ins, \
                t_ipc, r_ipc, signed_float4(t_ipc - r_ipc), \
                tl_brp[$1, $2], $14, \
                t_brm, r_brm, signed_int(t_brm - r_brm), miss_ratio(t_brm, r_brm), \
                t_l1d, r_l1d, signed_int(t_l1d - r_l1d), miss_ratio(t_l1d, r_l1d), \
                t_l1i, r_l1i, signed_int(t_l1i - r_l1i), miss_ratio(t_l1i, r_l1i)
        }
    ' "$WORKDIR/cycle-summary.tsv" "$WORKDIR/cycle-summary.tsv" > "$WORKDIR/cycle-ratios.tsv"
    LC_ALL=C awk -F '\t' -v OFS="$(printf '\t')" -v cases="$_bcr_cases" '
        function signed_int(v) {
            if (v == 0) return "+0"
            return sprintf("%+.0f", v)
        }
        function signed_float4(v,    s) {
            s = sprintf("%+.4f", v)
            if (s == "-0.0000") s = "+0.0000"
            return s
        }
        function fmt_miss_gm(na_flag, log_sum, count) {
            if (na_flag || count == 0) return "n/a"
            return sprintf("%.6f", exp(log_sum / count))
        }
        BEGIN {
            n = split(cases, names, ",")
            for (i = 1; i <= n; i++) selected[names[i]] = 1
            print "mode", "reference", "pairs", "geomean_cycles_ratio_x", \
                "geomean_instructions_ratio_x", "geomean_ipc_ratio_x", "mean_ipc_delta", \
                "branch_misses_delta", "geomean_branch_misses_ratio_x", \
                "l1d_misses_delta", "geomean_l1d_misses_ratio_x", \
                "l1i_misses_delta", "geomean_l1i_misses_ratio_x"
        }
        NR > 1 && (cases == "" || $1 in selected) {
            key = $2 SUBSEP $3
            if (!(key in pairs)) order[++groups] = key
            pairs[key]++
            cyc_log[key] += log(($4 + 0.0) / ($5 + 0.0))
            ins_log[key] += log(($7 + 0.0) / ($8 + 0.0))
            t_ipc = ($7 + 0.0) / ($4 + 0.0)
            r_ipc = ($8 + 0.0) / ($5 + 0.0)
            ipc_log[key] += log(t_ipc / r_ipc)
            ipc_delta_sum[key] += (t_ipc - r_ipc)
            brm_delta[key] += ($15 + 0) - ($16 + 0)
            l1d_delta[key] += ($19 + 0) - ($20 + 0)
            l1i_delta[key] += ($23 + 0) - ($24 + 0)
            if (($15 + 0) > 0 && ($16 + 0) > 0) brm_log[key] += log(($15 + 0.0) / ($16 + 0.0))
            else brm_na[key] = 1
            if (($19 + 0) > 0 && ($20 + 0) > 0) l1d_log[key] += log(($19 + 0.0) / ($20 + 0.0))
            else l1d_na[key] = 1
            if (($23 + 0) > 0 && ($24 + 0) > 0) l1i_log[key] += log(($23 + 0.0) / ($24 + 0.0))
            else l1i_na[key] = 1
        }
        END {
            for (i = 1; i <= groups; i++) {
                key = order[i]
                split(key, fields, SUBSEP)
                p = pairs[key]
                printf "%s\t%s\t%d\t%.6f\t%.6f\t%.6f\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", \
                    fields[1], fields[2], p, \
                    exp(cyc_log[key] / p), \
                    exp(ins_log[key] / p), \
                    exp(ipc_log[key] / p), \
                    signed_float4(ipc_delta_sum[key] / p), \
                    signed_int(brm_delta[key]), fmt_miss_gm(brm_na[key], brm_log[key], p), \
                    signed_int(l1d_delta[key]), fmt_miss_gm(l1d_na[key], l1d_log[key], p), \
                    signed_int(l1i_delta[key]), fmt_miss_gm(l1i_na[key], l1i_log[key], p)
            }
        }
    ' "$WORKDIR/cycle-ratios.tsv" > "$WORKDIR/cycle-geomeans.tsv"
    cat "$WORKDIR/cycle-ratios.tsv"
    cat "$WORKDIR/cycle-geomeans.tsv"
}

bench_cycles_self_test() (
    WORKDIR="$1/cycle-self-test"
    case "$WORKDIR" in
        /*) ;;
        *) WORKDIR="$PWD/$WORKDIR" ;;
    esac
    rm -rf "$WORKDIR"
    mkdir -p "$WORKDIR/logs"
    _bcst_tab=$(printf '\t')

    # 1. Valid 6-event single-file parse.
    _bcst_file="$WORKDIR/sample6.stat"
    cat <<'EOF' > "$_bcst_file"
# perf stat

1000;;cycles:u;13150;100.00;;
2500;;instructions:u;13150;100.00;;
400;;branches:u;13150;100.00;;
20;;branch-misses:u;13150;100.00;;
30;;L1-dcache-load-misses:u;13150;100.00;;
10;;L1-icache-load-misses:u;13150;100.00;;
EOF
    _bcst_got=$(bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$_bcst_file") ||
        fail "valid 6-event sample rejected"
    [ "$_bcst_got" = "1000${_bcst_tab}2500${_bcst_tab}400${_bcst_tab}20${_bcst_tab}30${_bcst_tab}10" ] ||
        fail "unexpected 6-event parse output: $_bcst_got"

    # 2. Zero branch/miss counts are valid; zero cycles or instructions are not.
    cat <<'EOF' > "$_bcst_file"
1000;;cycles:u;13150;100.00;;
2000;;instructions:u;13150;100.00;;
0;;branches:u;13150;100.00;;
0;;branch-misses:u;13150;100.00;;
0;;L1-dcache-load-misses:u;13150;100.00;;
0;;L1-icache-load-misses:u;13150;100.00;;
EOF
    _bcst_got=$(bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$_bcst_file") ||
        fail "zero-miss sample rejected"
    [ "$_bcst_got" = "1000${_bcst_tab}2000${_bcst_tab}0${_bcst_tab}0${_bcst_tab}0${_bcst_tab}0" ] ||
        fail "unexpected zero-miss parse output: $_bcst_got"

    for _bcst_bad in \
        '0;;cycles:u;13150;100.00;;|2000;;instructions:u;13150;100.00;;|0;;branches:u;13150;100.00;;|0;;branch-misses:u;13150;100.00;;|0;;L1-dcache-load-misses:u;13150;100.00;;|0;;L1-icache-load-misses:u;13150;100.00;;' \
        '1000;;cycles:u;13150;100.00;;|0;;instructions:u;13150;100.00;;|0;;branches:u;13150;100.00;;|0;;branch-misses:u;13150;100.00;;|0;;L1-dcache-load-misses:u;13150;100.00;;|0;;L1-icache-load-misses:u;13150;100.00;;' \
        '1000;;cycles:u;13150;82.00;;|2000;;instructions:u;13150;100.00;;|10;;branches:u;13150;100.00;;|1;;branch-misses:u;13150;100.00;;|2;;L1-dcache-load-misses:u;13150;100.00;;|3;;L1-icache-load-misses:u;13150;100.00;;' \
        '1000;;cycles:u;13150;100.00;;|2000;;instructions:u;13150;100.00;;|10;;branches:u;13150;100.00;;|1;;branch-misses:u;13150;100.00;;|2;;L1-dcache-load-misses:u;13150;85.00;;|3;;L1-icache-load-misses:u;13150;100.00;;' \
        '1000;;cycles:u;13150;100.00;;|2000;;instructions:u;13150;100.00;;|10;;branches:u;13150;100.00;;|1;;branch-misses:u;13150;100.00;;|2;;L1-dcache-load-misses:u;13150;100.00;;|<not counted>;;L1-icache-load-misses:u;0;0.00;;' \
        '1000;;cycles:u;13150;100.00;;|2000;;instructions:u;13150;100.00;;|10;;branches:u;13150;100.00;;|1;;branch-misses:u;13150;100.00;;|2;;L1-dcache-load-misses:u;13150;100.00;;' \
        '1000;;cycles:u;13150;100.00;;|1000;;cycles:u;13150;100.00;;|2000;;instructions:u;13150;100.00;;|10;;branches:u;13150;100.00;;|1;;branch-misses:u;13150;100.00;;|2;;L1-dcache-load-misses:u;13150;100.00;;|3;;L1-icache-load-misses:u;13150;100.00;;'
    do
        printf '%s\n' "$_bcst_bad" | tr '|' '\n' > "$_bcst_file"
        if bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$_bcst_file" >/dev/null; then
            fail "invalid 6-event sample accepted: $_bcst_bad"
        fi
    done

    # 3. Split-group merge (5+1 and 3+3 reordering), duplicate & mux rejection.
    cat <<'EOF' > "$WORKDIR/g5.stat"
1000;;cycles:u;13150;100.00;;
2500;;instructions:u;13150;100.00;;
400;;branches:u;13150;100.00;;
20;;branch-misses:u;13150;100.00;;
30;;L1-dcache-load-misses:u;13150;100.00;;
EOF
    printf '10;;L1-icache-load-misses:u;13150;100.00;;\n' > "$WORKDIR/g1.stat"
    _bcst_got=$(bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$WORKDIR/g5.stat" "$WORKDIR/g1.stat") ||
        fail "5+1 split-group merge rejected"
    [ "$_bcst_got" = "1000${_bcst_tab}2500${_bcst_tab}400${_bcst_tab}20${_bcst_tab}30${_bcst_tab}10" ] ||
        fail "unexpected 5+1 merge output: $_bcst_got"

    cat <<'EOF' > "$WORKDIR/g3a.stat"
1000;;cycles:u;13150;100.00;;
2500;;instructions:u;13150;100.00;;
30;;L1-dcache-load-misses:u;13150;100.00;;
EOF
    cat <<'EOF' > "$WORKDIR/g3b.stat"
400;;branches:u;13150;100.00;;
20;;branch-misses:u;13150;100.00;;
10;;L1-icache-load-misses:u;13150;100.00;;
EOF
    _bcst_got=$(bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$WORKDIR/g3a.stat" "$WORKDIR/g3b.stat") ||
        fail "3+3 split-group merge rejected"
    [ "$_bcst_got" = "1000${_bcst_tab}2500${_bcst_tab}400${_bcst_tab}20${_bcst_tab}30${_bcst_tab}10" ] ||
        fail "unexpected 3+3 merge output: $_bcst_got"

    printf '10;;L1-icache-load-misses:u;13150;82.00;;\n' > "$WORKDIR/g1-mux.stat"
    if bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$WORKDIR/g5.stat" "$WORKDIR/g1-mux.stat" >/dev/null; then
        fail "multiplexed split-group merge accepted"
    fi
    printf '1000;;cycles:u;13150;100.00;;\n10;;L1-icache-load-misses:u;13150;100.00;;\n' > "$WORKDIR/g1-dup.stat"
    if bench_cycles_parse "$BENCH_CYCLES_EVENTS" "$WORKDIR/g5.stat" "$WORKDIR/g1-dup.stat" >/dev/null; then
        fail "duplicate event across split groups accepted"
    fi

    # 4. Fallback probing (6-in-1 -> 5+1 -> 3+3 -> 2+2+2 -> 1x6) and split measure.
    cat <<'EOF' > "$WORKDIR/fake-perf-template"
#!/bin/sh
max=${0##*-}
out=
events=
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) out=$2; shift 2 ;;
        -e) events=$2; shift 2 ;;
        --) shift; break ;;
        *) shift ;;
    esac
done
status=0
"$@" || status=$?
count=0
rem=$events
while [ -n "$rem" ]; do
    count=$((count + 1))
    case "$rem" in
        *,*) rem=${rem#*,} ;;
        *) rem= ;;
    esac
done
pct=100.00
if [ "$count" -gt "$max" ]; then pct=82.00; fi
{
    printf '# fake perf stat\n\n'
    rem=$events
    while [ -n "$rem" ]; do
        case "$rem" in
            *,*) ev=${rem%%,*}; rem=${rem#*,} ;;
            *) ev=$rem; rem= ;;
        esac
        case "$ev" in
            cycles:u) val=1000 ;;
            instructions:u) val=2500 ;;
            branches:u) val=500 ;;
            branch-misses:u) val=25 ;;
            L1-dcache-load-misses:u) val=40 ;;
            L1-icache-load-misses:u) val=10 ;;
            *) val=1 ;;
        esac
        printf '%s;;%s;13150;%s;;\n' "$val" "$ev" "$pct"
    done
} > "$out"
exit "$status"
EOF
    chmod +x "$WORKDIR/fake-perf-template"
    printf '#!/bin/sh\nprintf "ok\\n"\n' > "$WORKDIR/fake-bin"
    chmod +x "$WORKDIR/fake-bin"

    for _bcst_cap in 6 5 3 2 1; do
        cp "$WORKDIR/fake-perf-template" "$WORKDIR/fake-perf-$_bcst_cap"
        chmod +x "$WORKDIR/fake-perf-$_bcst_cap"
    done
    BENCH_PERF="$WORKDIR/fake-perf-6"
    bench_cycles_select_groups "$WORKDIR/logs/probe6" "$WORKDIR/fake-bin" || fail "6-in-1 probe failed"
    [ "$BENCH_CYCLES_GROUPS" = "$BENCH_CYCLES_EVENTS" ] || fail "6-PMC host did not choose 6-in-1: $BENCH_CYCLES_GROUPS"

    BENCH_PERF="$WORKDIR/fake-perf-5"
    bench_cycles_select_groups "$WORKDIR/logs/probe5" "$WORKDIR/fake-bin" || fail "5+1 probe failed"
    [ "$BENCH_CYCLES_GROUPS" = 'cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u;L1-icache-load-misses:u' ] ||
        fail "5-PMC host did not choose 5+1: $BENCH_CYCLES_GROUPS"

    BENCH_PERF="$WORKDIR/fake-perf-3"
    bench_cycles_select_groups "$WORKDIR/logs/probe3" "$WORKDIR/fake-bin" || fail "3+3 probe failed"
    [ "$BENCH_CYCLES_GROUPS" = 'cycles:u,instructions:u,L1-dcache-load-misses:u;branches:u,branch-misses:u,L1-icache-load-misses:u' ] ||
        fail "3-PMC host did not choose 3+3: $BENCH_CYCLES_GROUPS"

    BENCH_PERF="$WORKDIR/fake-perf-2"
    bench_cycles_select_groups "$WORKDIR/logs/probe2" "$WORKDIR/fake-bin" || fail "2+2+2 probe failed"
    [ "$BENCH_CYCLES_GROUPS" = 'cycles:u,instructions:u;branches:u,branch-misses:u;L1-dcache-load-misses:u,L1-icache-load-misses:u' ] ||
        fail "2-PMC host did not choose 2+2+2: $BENCH_CYCLES_GROUPS"

    BENCH_PERF="$WORKDIR/fake-perf-1"
    bench_cycles_select_groups "$WORKDIR/logs/probe1" "$WORKDIR/fake-bin" || fail "1x6 probe failed"
    [ "$BENCH_CYCLES_GROUPS" = 'cycles:u;instructions:u;branches:u;branch-misses:u;L1-dcache-load-misses:u;L1-icache-load-misses:u' ] ||
        fail "1-PMC host did not choose 1x6: $BENCH_CYCLES_GROUPS"

    # Exercise bench_cycles_measure end-to-end with 5+1 split groups and parity check.
    BENCH_PERF="$WORKDIR/fake-perf-5"
    BENCH_CYCLES_GROUPS='cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u;L1-icache-load-misses:u'
    CYCLE_RUNS=2
    printf 'benchmark\tmode\timplementation\trun\tcycles\tinstructions\tbranches\tbranch_misses\tl1d_misses\tl1i_misses\n' \
        > "$WORKDIR/cycle-runs.tsv"
    printf 'benchmark\tmode\timplementation\tmedian_cycles\tmin_cycles\tmax_cycles\truns\tmedian_instructions\tmedian_branches\tmedian_branch_misses\tmedian_l1d_misses\tmedian_l1i_misses\tipc\tbranch_miss_pct\n' \
        > "$WORKDIR/cycle-summary.tsv"
    printf 'ok\n' > "$WORKDIR/expected.stdout"
    : > "$WORKDIR/expected.stderr"
    bench_cycles_measure demo default typelisp 0 "$WORKDIR/expected.stdout" "$WORKDIR/expected.stderr" "$WORKDIR/fake-bin" ||
        fail "5+1 bench_cycles_measure failed"
    awk -F '\t' '
        NR == 2 && $0 == "demo\tdefault\ttypelisp\t1000\t1000\t1000\t2\t2500\t500\t25\t40\t10\t2.5000\t5.0000" { ok = 1 }
        END { exit ok ? 0 : 1 }
    ' "$WORKDIR/cycle-summary.tsv" || fail "unexpected split-group summary row"
    printf 'different\n' > "$WORKDIR/bad.stdout"
    if bench_cycles_measure demo default typelisp 0 "$WORKDIR/bad.stdout" "$WORKDIR/expected.stderr" "$WORKDIR/fake-bin" 2>/dev/null; then
        fail "bench_cycles_measure accepted stdout mismatch"
    fi

    # 5. Report self-test: IPC, branch_miss_pct, signed miss deltas, miss ratios (and n/a for ref=0).
    printf '%s\n' \
        'benchmark	mode	implementation	median_cycles	min_cycles	max_cycles	runs	median_instructions	median_branches	median_branch_misses	median_l1d_misses	median_l1i_misses	ipc	branch_miss_pct' \
        'kernel	default	typelisp	100	90	110	5	250	50	5	30	10	2.5000	10.0000' \
        'kernel	default	c-scalar	50	45	55	5	100	40	10	0	20	2.0000	25.0000' \
        'micro	default	typelisp	100	90	110	5	150	0	0	0	0	1.5000	n/a' \
        'micro	default	c-scalar	200	180	220	5	300	10	2	5	0	1.5000	20.0000' \
        'unsupported	avx2	clang	100	90	110	5	200	20	1	1	1	2.0000	5.0000' \
        > "$WORKDIR/cycle-summary.tsv"
    bench_cycles_report kernel >/dev/null
    awk -F '\t' '
        NR == 1 && $1 == "benchmark" && $6 == "ratio_x" && $12 == "ipc_delta" &&
            $17 == "branch_misses_delta" && $18 == "branch_misses_ratio_x" &&
            $21 == "l1d_misses_delta" && $22 == "l1d_misses_ratio_x" &&
            $25 == "l1i_misses_delta" && $26 == "l1i_misses_ratio_x" { hdr = 1 }
        NR == 2 && $1 == "kernel" && $2 == "default" && $3 == "c-scalar" &&
            $4 == 100 && $5 == 50 && $6 == "2.000000" &&
            $7 == 250 && $8 == 100 && $9 == "2.500000" &&
            $10 == "2.5000" && $11 == "2.0000" && $12 == "+0.5000" &&
            $13 == "10.0000" && $14 == "25.0000" &&
            $15 == 5 && $16 == 10 && $17 == "-5" && $18 == "0.500000" &&
            $19 == 30 && $20 == 0 && $21 == "+30" && $22 == "n/a" &&
            $23 == 10 && $24 == 20 && $25 == "-10" && $26 == "0.500000" { row1 = 1 }
        NR == 3 && $1 == "micro" && $6 == "0.500000" &&
            $12 == "+0.0000" && $13 == "n/a" && $14 == "20.0000" &&
            $17 == "-2" && $18 == "0.000000" &&
            $21 == "-5" && $22 == "0.000000" &&
            $25 == "+0" && $26 == "n/a" { row2 = 1 }
        END { exit (NR == 3 && hdr && row1 && row2) ? 0 : 1 }
    ' "$WORKDIR/cycle-ratios.tsv" || fail "cycle-ratios.tsv IPC/miss-delta outputs mismatch"
    awk -F '\t' '
        NR == 1 && $1 == "mode" && $4 == "geomean_cycles_ratio_x" &&
            $7 == "mean_ipc_delta" && $8 == "branch_misses_delta" &&
            $10 == "l1d_misses_delta" && $12 == "l1i_misses_delta" { hdr = 1 }
        NR == 2 && $0 == "default\tc-scalar\t1\t2.000000\t2.500000\t1.250000\t+0.5000\t-5\t0.500000\t+30\tn/a\t-10\t0.500000" { row = 1 }
        END { exit (NR == 2 && hdr && row) ? 0 : 1 }
    ' "$WORKDIR/cycle-geomeans.tsv" || fail "cycle-geomeans.tsv output mismatch"
    echo "[bench-cycles] perf stat 6-event parser, split-group, and report self-tests passed"
)
