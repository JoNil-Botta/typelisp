# Sourced by the offline proof ledger verifier. Each checked program has
# its own graph, including dependencies, SCCs and derived policy.

# Keep runs that can nearly fill a batch together. Related module names
# often share an eager dependency closure, so mixing a long run with its
# neighbors can add substantial observer work, while flushing short runs
# around every long run or splitting off a single-file family tail spawns
# redundant observer sessions. Plan once from the sorted census so both
# targets use the same explicit imports.
write_coverage_batches() {
    awk -v prefix="$2" '
        function stem(path) {
            sub(/(_.*|[.]tl)$/, "", path)
            return path
        }
        function write_batch(items, n,    out, i) {
            out = sprintf("%s%03d", prefix, batch++)
            for (i = 1; i <= n; i++) print items[i] > out
            close(out)
        }
        { paths[NR] = $0 }
        END {
            batch_size = 6
            misc_n = 0
            for (start = 1; start <= NR; start = end) {
                family = stem(paths[start])
                for (end = start + 1; end <= NR && stem(paths[end]) == family; end++) {}

                if (end - start >= batch_size - 1) {
                    i = start
                    while (i < end) {
                        rem = end - i
                        take = (rem == batch_size + 1) ? rem : (rem < batch_size ? rem : batch_size)
                        n = 0
                        for (j = i; j < i + take; j++) group[++n] = paths[j]
                        write_batch(group, n)
                        i += take
                    }
                } else {
                    for (i = start; i < end; i++) {
                        misc[++misc_n] = paths[i]
                        if (misc_n == batch_size) {
                            write_batch(misc, misc_n)
                            misc_n = 0
                        }
                    }
                }
            }
            if (misc_n > 0) write_batch(misc, misc_n)
        }
    ' "$1"
}

check_production_coverage() (
    coverage=$w/production-coverage
    mkdir "$coverage"
    cost_log=$coverage/costs
    total_allocated=0
    allocation_limit=$((24 * 1024 * 1024 * 1024))
    # Keep compiler and graph limits fixed. The observer resolves each path
    # with the compiler's canonical module identity and disables lazy loading.
    write_coverage_batches "$w/source-paths" "$coverage/modules-"
    : > "$coverage/declarations"
    : > "$coverage/policy"
    {
        printf 'schema\tstdlib-production-coverage-v1\n'
        printf 'route\teager-local-source\n'
        printf 'unchecked-route\tprebuilt-tli\nunchecked-route\tembedded-tlci\n'
        printf 'unchecked-route\tdefault-lazy-demand\n'
        printf 'configuration\tlinux\tnone\nconfiguration\twindows\tnone\n'
        printf 'module-columns\tpath\tbaseline-linux\tbaseline-windows\tlinux\twindows\n'
        for platform in linux windows; do
            measure observe "$tool/roots.tl" "$platform" > "$coverage/baseline"
            awk -F '\t' -v key="baseline-$platform" '$1 == "decl" {print key "\t" $0}' \
                "$coverage/baseline" >> "$coverage/declarations"
            for input in "$coverage/modules-"* "$tool/coverage-templates.tl"; do
                case "$input" in
                    *.tl) seed=templates; flag=--eager ;;
                    *) seed=${input##*/}; flag=--coverage-modules ;;
                esac
                group=$platform-$seed
                measure observe "$input" "$platform" "$flag" > "$coverage/raw"
                sort -u "$coverage/raw" > "$coverage/events"
                measure graph "$coverage/events" > "$coverage/reach"
                graph=$coverage/$group.graph
                sort -u "$coverage/events" "$coverage/reach" > "$graph"
                measure policy "$graph" tools/public-language-surface/policy.tsv > "$coverage/raw-policy"
                sort -u "$coverage/raw-policy" > "$coverage/policy-rows"
                digest=$(sha256sum < "$coverage/policy-rows")
                printf 'profile\t%s\t%s\n' "$group" "${digest%% *}" >> "$coverage/policy"
                digest=$(sha256sum < "$graph")
                printf 'graph\t%s\t%s\n' "$group" "${digest%% *}"
                awk -F '\t' -v key="$platform" '$1 == "decl" {print key "\t" $0}' \
                    "$coverage/events" >> "$coverage/declarations"
                if [ "$seed" = templates ]; then
                    awk -F '\t' -v key="$platform" '$1 == "decl" && $8 != "-" {
                        print "specialization\t" key "\t" $8 "\t" $10
                    }' "$coverage/events" > "$coverage/generated"
                    [ -s "$coverage/generated" ] || die "no checked template specialization for $platform"
                    sort -u "$coverage/generated"
                fi
            done
        done
        # A declaration can be reached from multiple checks on the same target.
        sort -u -t "$tab" -k1,1 -k5,5 -k3,3 -k9,9 "$coverage/declarations" > "$coverage/distinct"
        measure coverage "$w/source-paths" "$coverage/distinct"
    } > "$coverage/index"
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
