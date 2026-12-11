# Sourced by the offline proof ledger verifier. Each checked program has
# its own graph, including dependencies, SCCs and derived policy.

. "$ROOT/scripts/lib-ci-timing.sh"

# Name each batch by its family, or by the pair of initial letters (a-b,
# c-d, ...) for families of fewer than five files, and cut each name in
# census order into batches of up to six files. Related modules share an
# eager dependency closure. A new module can only move files between the
# batches of its own name.
write_coverage_batches() {
    awk -v prefix="$2" '
        function stem(path) {
            sub(/(_.*|[.]tl)$/, "", path)
            return path
        }
        substr($0, 1, 7) != "stdlib/" { exit 1 }
        { paths[NR] = $0; size[stem($0)]++ }
        END {
            alphabet = "abcdefghijklmnopqrstuvwxyz"
            for (i = 1; i <= NR; i++) {
                family = stem(paths[i])
                name = substr(family, 8)
                if (size[family] >= 5) {
                    gsub("/", ".", name)
                    bucket = "family-" name
                } else {
                    letter = index(alphabet, substr(name, 1, 1))
                    if (letter) bucket = "letters-" substr(alphabet, letter - (letter - 1) % 2, 2)
                    else bucket = "letters-" substr(name, 1, 1)
                }
                output = sprintf("%s%s-%d", prefix, bucket, int(filled[bucket]++ / 6))
                print paths[i] >> output
                close(output)
            }
        }
    ' "$1" || die 'cannot plan production coverage batches'
}

# Split one checked group into owner-local slices. A graph or policy row
# belongs to the file that declares its first checked ID, and the authority
# rows stay together. Print one shard row per file with the digests of its
# exact sorted graph and policy slices ("-" for no policy rows), and the
# authority digest for the group's own authority.d/GROUP.tsv. A row without
# a declaring census file or ROOT fails the group. ROOT is the group's one owner outside stdlib/, named by its base name.
# Usage: write_coverage_slices GRAPH POLICY GROUP WORKDIR ROOT
write_coverage_slices() {
    mkdir "$4" || return 1
    awk -F '\t' -v OFS='\t' -v group="$3" '
        FNR == 1 { pass++ }
        pass == 1 { if ($1 == "decl") owner[$2] = $4; next }
        {
            id = $2
            if (pass == 3) {
                if ($1 == "authority" || $1 == "authority-columns") {
                    print "authority", "p", $0
                    next
                }
                if ($1 == "missing-policy") id = $3
            }
            if (!(id in owner)) {
                printf "proof-ledger: unassigned production coverage row in %s: %s\n", group, $0 > "/dev/stderr"
                exit 1
            }
            print owner[id], (pass == 2 ? "g" : "p"), $0
        }
    ' "$1" "$1" "$2" > "$4/rows" || return 1
    sort -s -t "$tab" -k1,1 -k2,2 "$4/rows" > "$4/sorted" || return 1
    awk -F '\t' -v dir="$4" '
        $1 != owner || $2 != kind {
            if (output != "") close(output)
            owner = $1; kind = $2
            output = dir "/" ++slice
            print slice "\t" owner "\t" kind > (dir "/map")
        }
        { sub(/^[^\t]*\t[^\t]*\t/, ""); print > output }
    ' "$4/sorted" || return 1
    [ -s "$4/map" ] || { echo "proof-ledger: empty production coverage group $3" >&2; return 1; }
    (cd "$4" && sha256sum -- [0-9]*) > "$4/digests" || return 1
    awk -v OFS='\t' -v group="$3" -v root="$5" '
        FILENAME ~ /digests$/ { sub(/^[*]/, "", $2); digest[$2] = $1; next }
        {
            split($0, f, "\t")
            if (f[3] == "g") graph[f[2]] = digest[f[1]]
            else profile[f[2]] = digest[f[1]]
            seen[f[2]] = 1
        }
        END {
            for (owner in seen) {
                if (owner == "authority") {
                    print "authority.d/" group ".tsv", "authority", group, profile[owner]
                    continue
                }
                if (owner == root) {
                    name = root
                    sub(/^.*\//, "", name)
                    sub(/[.]tl$/, ".tsv", name)
                } else if (substr(owner, 1, 7) == "stdlib/") name = substr(owner, 8) ".tsv"
                else {
                    printf "proof-ledger: production coverage owner outside the census in %s: %s\n", group, owner > "/dev/stderr"
                    exit 1
                }
                if (!(owner in graph)) {
                    printf "proof-ledger: policy rows without a graph slice in %s: %s\n", group, owner > "/dev/stderr"
                    exit 1
                }
                print name, "group", group, graph[owner], (owner in profile ? profile[owner] : "-")
            }
        }
    ' "$4/digests" "$4/map" || return 1
}

# Each coverage group (a baseline observe, or one batch or template seed
# on one target) is charged against its own allocation budget inside its
# worker. A group runs one observer, then the graph and policy tools. The
# budget comes from measurement, not from the per-process caps: those sum to
# 1,216 MiB (observe 1,024, graph 96, policy 96), above this budget. The
# largest measured group allocates 1,031.5 MiB: 906.3 MiB in the observer
# (1.13x under its cap) and 125.2 MiB in graph and policy. That leaves 1.07x
# headroom under the 1,106 MiB budget.
coverage_group_budget=$((1106 * 1024 * 1024))

# The aggregate cap scales with the group count, at a mean budget per
# group. The 82 groups, the 2 baselines included, allocate 26.34 GB
# locally, a mean of 306 MiB; 400 MiB leaves 31% headroom. Without the
# baselines, the 80 groups allocate 26.03 GB locally and 25.48 to 25.82 GB
# on hosted Linux and Windows.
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
            write_coverage_slices "$_pcw_out.graph" "$_pcw_out.policy-rows" "$_pcw_key" \
                "$_pcw_out.slices" "$tool/coverage-templates.tl" > "$_pcw_out.shard-rows" || return 1
            awk -F '\t' -v key="$_pcw_platform" '$1 == "decl" {print key "\t" $0}' \
                "$_pcw_out.events" > "$_pcw_out.declarations" || return 1
            if [ "$_pcw_flag" = --eager ]; then
                awk -F '\t' -v key="$_pcw_platform" '$1 == "decl" && $8 != "-" {
                    print "coverage-templates.tsv\tspecialization\t" key "\t" $8 "\t" $10
                }' "$_pcw_out.events" > "$_pcw_out.generated" || return 1
            fi
            rm -rf "$_pcw_out.raw" "$_pcw_out.reach" "$_pcw_out.raw-policy" "$_pcw_out.policy-rows" "$_pcw_out.slices" || return 1
        fi
        printf '0\n' > "$_pcw_out.rc" || return 1
    done < "$_pcw_work/tasks"
}

# Write each row of a sorted stream to the shard named by its first field,
# below DIR, without that field. Shard names may contain directories.
# Usage: write_shard_files ROWS DIR
write_shard_files() {
    cut -f 1 "$1" | sed -n 's|/[^/]*$||p' | sort -u | while IFS= read -r _wsf_dir; do
        mkdir -p "$2/$_wsf_dir" || exit 1
    done || return 1
    awk -F '\t' -v dir="$2" '
        $1 != name {
            if (output != "") close(output)
            name = $1
            output = dir "/" name
        }
        { sub(/^[^\t]*\t/, ""); print > output }
    ' "$1"
}

# The tracked directory must hold exactly the generated files and bytes.
# Usage: check_snapshot_shards TRACKED GENERATED ENTRY-MESSAGE DRIFT-MESSAGE
check_snapshot_shards() {
    compare_snapshot_entries "$1" "$2" "$3"
    _ccs_same=
    if snapshot_trees_match "$1" "$2"; then _ccs_same=same; fi
    while IFS= read -r _ccs_name; do
        _ccs_name=${_ccs_name#./}
        [ -d "$2/$_ccs_name" ] && continue
        compare_snapshot "$1/$_ccs_name" "$2/$_ccs_name" "$4" $_ccs_same
    done < "$w/generated-shards"
}

check_coverage_shards() {
    check_snapshot_shards "$1" "$2" 'missing or orphan production coverage shard' 'production coverage drift'
}

expect_coverage_rejection() {
    _ecr_message=$1; shift
    if ("$@") > "$coverage/rejected" 2>&1; then die "production coverage accepted: $_ecr_message"; fi
    grep -Fq -- "$_ecr_message" "$coverage/rejected" || {
        cat "$coverage/rejected" >&2
        die "production coverage rejected without: $_ecr_message"
    }
}

# A stale digest, a missing shard and an extra shard must each be rejected,
# for source and authority shards, and so must graph and policy rows that
# no census file declares.
test_coverage_shards() (
    fixture=$coverage/fixture
    cp -R "$1" "$fixture"
    check_coverage_shards "$fixture" "$1"
    for pattern in '*.tl.tsv' '*/authority.d/*.tsv'; do
        shard=$(find "$fixture" -type f -path "$pattern" | sort | head -n 1)
        cp "$shard" "$coverage/original"
        awk -F '\t' -v OFS='\t' '!done && ($1 == "group" || $1 == "authority") { $4 = "0000000000000000000000000000000000000000000000000000000000000000"; done = 1 } { print }' \
            "$coverage/original" > "$shard"
        expect_coverage_rejection 'production coverage drift' check_coverage_shards "$fixture" "$1"
        rm "$shard"
        expect_coverage_rejection 'missing or orphan production coverage shard' check_coverage_shards "$fixture" "$1"
        cp "$coverage/original" "$shard"
        cp "$coverage/original" "${shard%/*}/orphan.tsv"
        expect_coverage_rejection 'missing or orphan production coverage shard' check_coverage_shards "$fixture" "$1"
        rm "${shard%/*}/orphan.tsv"
    done
    check_coverage_shards "$fixture" "$1"
    graph=$(find "$coverage" -maxdepth 1 -name 'linux-*.graph' | sort | head -n 1)
    : > "$coverage/no-policy"
    { cat "$graph"; printf 'call\tfunction:stdlib.unowned/source\tfunction:stdlib.unowned/target\n'; } > "$coverage/unowned.graph"
    expect_coverage_rejection 'unassigned production coverage row' \
        write_coverage_slices "$coverage/unowned.graph" "$coverage/no-policy" unowned "$coverage/unowned-graph" "$tool/coverage-templates.tl"
    printf 'operation\tfunction:stdlib.unowned/source\tsurface:unsafe\tunassessed\n' > "$coverage/unowned.policy"
    expect_coverage_rejection 'unassigned production coverage row' \
        write_coverage_slices "$graph" "$coverage/unowned.policy" unowned "$coverage/unowned-policy" "$tool/coverage-templates.tl"
)

# Concatenate the group outputs in plan order, one process per output
# instead of one per group. The first pass makes the checks in plan order.
merge_coverage_pool() {
    set --
    while IFS='|' read -r group platform input flag; do
        [ -f "$pool/$group.rc" ] || die "missing production coverage result for $group"
        if [ "$flag" = --eager ]; then
            [ -s "$pool/$group.generated" ] || die "no checked template specialization for $platform"
            sort -u "$pool/$group.generated" > "$pool/$group.generated-rows"
        fi
        set -- "$@" "$pool/$group.costs"
    done < "$pool/tasks"
    cat -- "$@" > "$cost_log"
    set --
    while IFS='|' read -r group platform input flag; do
        set -- "$@" "$pool/$group.declarations"
    done < "$pool/tasks"
    cat -- "$@" > "$coverage/declarations"
    set --
    while IFS='|' read -r group platform input flag; do
        [ -n "$flag" ] || continue
        set -- "$@" "$pool/$group.shard-rows"
        [ "$flag" != --eager ] || set -- "$@" "$pool/$group.generated-rows"
    done < "$pool/tasks"
    : > "$coverage/rows"
    [ "$#" -eq 0 ] || cat -- "$@" > "$coverage/rows"
    set --
    while IFS='|' read -r group platform input flag; do
        [ -n "$flag" ] || continue
        set -- "$@" "$pool/$group.graph"
    done < "$pool/tasks"
    [ "$#" -eq 0 ] || mv -- "$@" "$coverage/"
}

check_production_coverage() (
    ci_timing_set_now_ms
    coverage_started_ms=$CI_TIMING_NOW_MS
    coverage=$w/production-coverage
    mkdir "$coverage"
    cost_log=$coverage/costs
    pool=$coverage/pool
    mkdir "$pool" "$coverage/plan"
    # Keep compiler and graph limits fixed. The observer resolves each path
    # with the compiler's canonical module identity and disables lazy loading.
    write_coverage_batches "$w/source-paths" "$coverage/plan/"
    : > "$pool/tasks"
    for platform in linux windows; do
        printf 'baseline-%s|%s|%s|\n' "$platform" "$platform" "$tool/roots.tl" >> "$pool/tasks"
        for input in "$coverage/plan/"* "$tool/coverage-templates.tl"; do
            case "$input" in
                *.tl) seed=templates; flag=--eager ;;
                *) seed=${input##*/}; flag=--coverage-modules ;;
            esac
            printf '%s-%s|%s|%s|%s\n' "$platform" "$seed" "$platform" "$input" "$flag" >> "$pool/tasks"
        done
    done
    groups=$(($(wc -l < "$pool/tasks")))
    run_parallel_workers coverage_worker "$groups" "$pool" || die 'production coverage worker failed'
    merge_coverage_pool
    check_coverage_allocation "$cost_log" "$groups"
    # A declaration can be reached from multiple checks on the same target.
    sort -u -t "$tab" -k1,1 -k5,5 -k3,3 -k9,9 "$coverage/declarations" > "$coverage/distinct"
    measure coverage "$w/source-paths" "$coverage/distinct" > "$coverage/modules"
    # Each census file gets its own shard, at its stdlib-relative path with
    # .tsv appended. The template program has one shard, each checked group
    # its authority.d/ shard, and the index carries the fixed header.
    awk -F '\t' '{ print substr($2, 8) ".tsv\t" $0 }' "$coverage/modules" >> "$coverage/rows"
    sort "$coverage/rows" > "$coverage/sorted-rows"
    cut -f 1 "$coverage/sorted-rows" | uniq > "$coverage/shard-names"
    {
        sed 's|^stdlib/||; s|$|.tsv|' "$w/source-paths"
        awk -F '|' '$4 != "" { print "authority.d/" $1 ".tsv" }' "$pool/tasks"
        printf 'coverage-templates.tsv\n'
    } | sort > "$coverage/expected-names"
    rm -rf "$pool"
    diff -u "$coverage/expected-names" "$coverage/shard-names" >&2 ||
        die 'production coverage shards do not match the census'
    shards=$coverage/coverage.d
    mkdir "$shards"
    write_shard_files "$coverage/sorted-rows" "$shards" || die 'cannot write production coverage shards'
    {
        printf 'schema\tstdlib-production-coverage-v2\n'
        printf 'route\teager-local-source\n'
        printf 'unchecked-route\tprebuilt-tli\nunchecked-route\tembedded-tlci\n'
        printf 'unchecked-route\tdefault-lazy-demand\n'
        printf 'configuration\tlinux\tnone\nconfiguration\twindows\tnone\n'
        printf 'module-columns\tpath\tbaseline-linux\tbaseline-windows\tlinux\twindows\n'
        printf 'group-columns\tgroup\tgraph-sha256\tprofile-sha256\n'
        printf 'authority-columns\tgroup\tsha256\n'
        printf 'specialization-columns\ttarget\tkey\tpath\n'
    } > "$shards/index.tsv"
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
    test_coverage_shards "$shards"
    case "$1" in
        --regenerate-coverage)
            rm -rf "$tool/coverage.d"
            mv "$shards" "$tool/coverage.d"
            ;;
        *)
            check_coverage_shards "$tool/coverage.d" "$shards"
            ;;
    esac
    if [ "$1" = --emit-coverage ]; then
        cat "$shards/index.tsv"
        (cd "$shards" && find . -type f ! -name index.tsv -print) | sort | while IFS= read -r name; do
            printf 'coverage-shard\t%s\n' "${name#./}"
            cat "$shards/${name#./}"
        done
        for graph in "$coverage/"*.graph; do
            name=${graph##*/}
            printf 'checked-graph\t%s\n' "${name%.graph}"
            cat "$graph"
        done
    fi
    awk -F '\t' '
        {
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
    ' "$coverage/modules" >&2
    awk -F '\t' -v allocated="$total_allocated" '
        $4 > peak { peak = $4 }
        { elapsed += $5 }
        END {
            printf "audit-cost coverage processes=%d allocated_bytes=%s max_peak_live_bytes=%.0f tool_ms=%.0f\n",
                NR, allocated, peak, elapsed
        }
    ' "$cost_log" >&2
    ci_timing_set_now_ms
    echo "audit-cost coverage-wall ms=$((CI_TIMING_NOW_MS - coverage_started_ms))" >&2
)
