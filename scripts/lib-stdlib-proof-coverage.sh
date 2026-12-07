# Sourced by the offline proof ledger verifier. Each checked program has
# its own graph, including dependencies, SCCs and derived policy.

# Keep runs that can nearly fill a batch together. Related module names
# often share an eager dependency closure, so mixing a long run with its
# neighbors can add substantial observer work. Plan once from the sorted
# census so both targets use the same explicit imports.
write_coverage_batches() {
    awk -v prefix="$2" '
        function stem(path) {
            sub(/(_.*|[.]tl)$/, "", path)
            return path
        }
        function flush() {
            if (count) close(output)
            count = 0
        }
        function append(path) {
            if (!count) output = sprintf("%s%03d", prefix, batch++)
            print path > output
            if (++count == batch_size) flush()
        }
        { paths[NR] = $0 }
        END {
            batch_size = 6
            for (start = 1; start <= NR; start = end) {
                family = stem(paths[start])
                for (end = start + 1; end <= NR && stem(paths[end]) == family; end++) {}

                separate = (end - start >= batch_size - 1)
                if (separate) flush()
                for (i = start; i < end; i++) append(paths[i])
                if (separate) flush()
            }
            flush()
        }
    ' "$1"
}

# Each coverage group (a baseline observe, or one batch or template seed
# on one target) is charged against its own allocation budget inside its
# worker. The largest measured group allocates 602 MiB, and hosted Windows
# allocates about 1.3% more than Linux. 768 MiB leaves 27% headroom and
# covers one observer at its 640 MiB process cap plus graph and policy.
coverage_group_budget=$((768 * 1024 * 1024))

# The aggregate cap scales with the group count, at a mean budget per
# group. The 80 groups allocate 26.03 GB locally and 25.48 to 25.82 GB on
# hosted Linux and Windows, a mean of 310 MiB. 400 MiB leaves 29% headroom.
# Charge every merged group row, then the census coverage tool, against it.
coverage_group_mean_budget=$((400 * 1024 * 1024))
check_coverage_allocation() {
    total_allocated=$(awk -F '\t' '{ total += $3 } END { printf "%.0f", total }' "$1") ||
        die 'cannot total production coverage allocation'
    allocation_cap='production coverage allocation cap'
    allocation_limit=$((coverage_group_mean_budget * $2))
    [ "$total_allocated" -le "$allocation_limit" ] ||
        die "$allocation_cap exceeded for $2 groups: $total_allocated bytes"
}

# Run claimed groups. A worker leaves its outputs, cost rows and finally
# its .rc marker under the group key, so the merge can keep plan order.
coverage_worker() {
    _pcw_work=$1
    _pcw_idx=0
    while IFS='|' read -r _pcw_key _pcw_platform _pcw_input _pcw_flag; do
        _pcw_idx=$((_pcw_idx + 1))
        claim_task "$_pcw_work/claim.$_pcw_idx" || continue
        _pcw_out=$_pcw_work/$_pcw_key
        cost_log=$_pcw_out.costs
        measure_sample=$_pcw_out.sample
        allocation_cap="coverage group $_pcw_key allocation budget"
        allocation_limit=$coverage_group_budget
        total_allocated=0
        : > "$cost_log" || return 1
        if [ -z "$_pcw_flag" ]; then
            measure observe "$_pcw_input" "$_pcw_platform" < /dev/null > "$_pcw_out.events" || return 1
            awk -F '\t' -v key="$_pcw_key" '$1 == "decl" {print key "\t" $0}' \
                "$_pcw_out.events" > "$_pcw_out.declarations" || return 1
        else
            measure observe "$_pcw_input" "$_pcw_platform" "$_pcw_flag" < /dev/null > "$_pcw_out.raw" || return 1
            sort -u "$_pcw_out.raw" > "$_pcw_out.events" || return 1
            measure graph "$_pcw_out.events" < /dev/null > "$_pcw_out.reach" || return 1
            sort -u "$_pcw_out.events" "$_pcw_out.reach" > "$_pcw_out.graph" || return 1
            measure policy "$_pcw_out.graph" tools/public-language-surface/policy.tsv < /dev/null > "$_pcw_out.raw-policy" || return 1
            sort -u "$_pcw_out.raw-policy" > "$_pcw_out.policy-rows" || return 1
            _pcw_digest=$(sha256sum < "$_pcw_out.policy-rows") || return 1
            printf 'profile\t%s\t%s\n' "$_pcw_key" "${_pcw_digest%% *}" > "$_pcw_out.profile" || return 1
            _pcw_digest=$(sha256sum < "$_pcw_out.graph") || return 1
            printf 'graph\t%s\t%s\n' "$_pcw_key" "${_pcw_digest%% *}" > "$_pcw_out.digest" || return 1
            awk -F '\t' -v key="$_pcw_platform" '$1 == "decl" {print key "\t" $0}' \
                "$_pcw_out.events" > "$_pcw_out.declarations" || return 1
            if [ "$_pcw_flag" = --eager ]; then
                awk -F '\t' -v key="$_pcw_platform" '$1 == "decl" && $8 != "-" {
                    print "specialization\t" key "\t" $8 "\t" $10
                }' "$_pcw_out.events" > "$_pcw_out.generated" || return 1
            fi
            rm -f "$_pcw_out.raw" "$_pcw_out.reach" "$_pcw_out.raw-policy" "$_pcw_out.policy-rows" || return 1
        fi
        printf '0\n' > "$_pcw_out.rc" || return 1
    done < "$_pcw_work/tasks"
}

check_production_coverage() (
    coverage=$w/production-coverage
    mkdir "$coverage"
    cost_log=$coverage/costs
    pool=$coverage/pool
    mkdir "$pool"
    # Keep compiler and graph limits fixed. The observer resolves each path
    # with the compiler's canonical module identity and disables lazy loading.
    write_coverage_batches "$w/source-paths" "$coverage/modules-"
    : > "$pool/tasks"
    for platform in linux windows; do
        printf 'baseline-%s|%s|%s|\n' "$platform" "$platform" "$tool/roots.tl" >> "$pool/tasks"
        for input in "$coverage/modules-"* "$tool/coverage-templates.tl"; do
            case "$input" in
                *.tl) seed=templates; flag=--eager ;;
                *) seed=${input##*/}; flag=--coverage-modules ;;
            esac
            printf '%s-%s|%s|%s|%s\n' "$platform" "$seed" "$platform" "$input" "$flag" >> "$pool/tasks"
        done
    done
    groups=$(($(wc -l < "$pool/tasks")))
    run_parallel_workers coverage_worker "$groups" "$pool" || die 'production coverage worker failed'
    : > "$cost_log"
    : > "$coverage/declarations"
    : > "$coverage/policy"
    {
        printf 'schema\tstdlib-production-coverage-v1\n'
        printf 'route\teager-local-source\n'
        printf 'unchecked-route\tprebuilt-tli\nunchecked-route\tembedded-tlci\n'
        printf 'unchecked-route\tdefault-lazy-demand\n'
        printf 'configuration\tlinux\tnone\nconfiguration\twindows\tnone\n'
        printf 'module-columns\tpath\tbaseline-linux\tbaseline-windows\tlinux\twindows\n'
        while IFS='|' read -r group platform input flag; do
            [ -f "$pool/$group.rc" ] || die "missing production coverage result for $group"
            cat "$pool/$group.costs" >> "$cost_log"
            cat "$pool/$group.declarations" >> "$coverage/declarations"
            [ -n "$flag" ] || continue
            cat "$pool/$group.digest"
            cat "$pool/$group.profile" >> "$coverage/policy"
            mv "$pool/$group.graph" "$coverage/$group.graph"
            if [ "$flag" = --eager ]; then
                [ -s "$pool/$group.generated" ] || die "no checked template specialization for $platform"
                sort -u "$pool/$group.generated"
            fi
        done < "$pool/tasks"
        check_coverage_allocation "$cost_log" "$groups"
        # A declaration can be reached from multiple checks on the same target.
        sort -u -t "$tab" -k1,1 -k5,5 -k3,3 -k9,9 "$coverage/declarations" > "$coverage/distinct"
        measure coverage "$w/source-paths" "$coverage/distinct"
    } > "$coverage/index"
    rm -rf "$pool"
    # Keep the census and generated events, but remove a module's checked
    # source declarations. That module must lose coverage on both targets.
    missing=$(head -n 1 "$w/source-paths")
    awk -F '\t' -v missing="$missing" '$5 != missing || $9 != "-"' \
        "$coverage/distinct" > "$coverage/mutated"
    if "$w/coverage$suffix" "$w/source-paths" "$coverage/mutated" \
        > "$coverage/mutated-index" 2> "$coverage/mutated-error"; then
        die "production coverage accepted a census path without checked source declarations"
    fi
    grep -Fxq "proof-ledger: no checked source declaration for $missing" "$coverage/mutated-error" ||
        die "production coverage mutation failed without identifying $missing"
    case "$1" in
        --regenerate-coverage)
            mv "$coverage/index" "$tool/coverage.tsv"
            mv "$coverage/policy" "$tool/coverage-policy.tsv"
            ;;
        *)
            compare_snapshot "$tool/coverage.tsv" "$coverage/index" 'production coverage drift'
            compare_snapshot "$tool/coverage-policy.tsv" "$coverage/policy" 'production coverage authority drift'
            ;;
    esac
    if [ "$1" = --emit-coverage ]; then
        cat "$coverage/index"
        for graph in "$coverage/"*.graph; do
            name=${graph##*/}
            printf 'checked-graph\t%s\n' "${name%.graph}"
            cat "$graph"
        done
    fi
    awk -F '\t' '
        $1 == "module" {
            sources++
            baseline += ($3 || $4)
            checked += ($5 || $6)
            linux += ($5 > 0)
            windows += ($6 > 0)
        }
        END {
            printf "proof-ledger: source modules with declaration events %d/%d baseline, %d/%d eager (%d Linux, %d Windows)\n",
                baseline, sources, checked, sources, linux, windows
        }
    ' "$tool/coverage.tsv" >&2
    awk -F '\t' -v allocated="$total_allocated" '
        $4 > peak { peak = $4 }
        { elapsed += $5 }
        END {
            printf "audit-cost coverage processes=%d allocated_bytes=%s max_peak_live_bytes=%.0f tool_ms=%.0f\n",
                NR, allocated, peak, elapsed
        }
    ' "$cost_log" >&2
)
