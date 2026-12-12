#!/usr/bin/env sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
configure_toolchain
base=${CRYPTO_STACK_SCRUB_WORKDIR:-target/exp/crypto-stack-scrub}
mkdir -p "$base"
work=$(mktemp -d "$base/run.XXXXXX")
sha256sum -c tests/fixtures/crypto-aes/stack-residue-mutants.sha256
cat > "$work/inline-files.txt" <<'EOF'
stdlib/tests/crypto_aes_lifecycle_inline.tl
stdlib/tests/crypto_aes_kat_inline.tl
stdlib/tests/crypto_aes128_gcm_kat_inline.tl
stdlib/tests/crypto_aes128_gcm_inline.tl
stdlib/tests/crypto_aes_core_inline.tl
stdlib/tests/crypto_aes_fips_inline.tl
stdlib/tests/crypto_aes_work_inline.tl
EOF
sha256sum "$COMPILER" "$0" scripts/check-crypto-stack-scrub.sh \
    stdlib/crypto_aes_core.tl stdlib/crypto_aes128_gcm.tl \
    stdlib/crypto_ghash_core.tl stdlib/crypto_secret.tl \
    stdlib/crypto_stack_scrub.tl stdlib/crypto_p256_secret.tl stdlib/crypto_p256.tl \
    stdlib/crypto_prime_curve.tl \
    stdlib/crypto_p256_ecdh.tl stdlib/crypto_random.tl \
    tests/fixtures/crypto-aes/stack-residue.tl \
    tests/fixtures/crypto-aes/stack-residue-mutants.tsv > "$work/inputs.sha256"
set --
while IFS= read -r input; do
    set -- "$@" "$input"
done < "$work/inline-files.txt"
sha256sum "$@" >> "$work/inputs.sha256"

run_probe() {
    probe_output="$work/opt$1-$2"
    build=production
    case "$3" in 16|17|-16|-17) build=injected ;; esac
    if [ "$2" = positive-injected ]; then build=injected; fi
    scripts/check-crypto-stack-scrub.sh "$work/opt$1-$build.s" "$probe_output" "$NL_BOOTSTRAP_TARGET" "$1" "$3" "$build"
    assemble_and_link "$COMPILER" crypto-stack-residue "$probe_output/probe.s" "$probe_output/probe.$NL_OBJ_EXT" "$probe_output/probe$NL_BIN_EXT"
    status=0
    "$probe_output/probe$NL_BIN_EXT" > "$probe_output/stdout" 2> "$probe_output/stderr" || status=$?
    printf '%s\t%s\t%s\t%s\n' "$NL_BOOTSTRAP_TARGET" "$1" "$2" "$status" > "$probe_output/result.tsv"
    if [ "$status" != "$4" ] || [ -s "$probe_output/stdout" ] || [ -s "$probe_output/stderr" ]; then
        echo "residue probe failed: target=$NL_BOOTSTRAP_TARGET opt=$1 mutant=$2 exit=$status expected=$4" >&2
        exit 1
    fi
}

# Wait for the whole wave and publish outputs in manifest order. If more
# than one job fails, the first failure is the one the serial gate reported.
finish_probes() {
    first_failure=0
    for job do
        pid=${job%%:*}
        job_name=${job#*:}
        job_output="$work/opt$opt-$job_name"
        job_status=0
        wait "$pid" || job_status=$?
        [ "$first_failure" -eq 0 ] || continue
        [ ! -s "$job_output.out" ] || cat "$job_output.out"
        [ ! -s "$job_output.err" ] || cat "$job_output.err" >&2
        if [ -f "$job_output/result.tsv" ]; then
            IFS= read -r result < "$job_output/result.tsv"
            printf '%s\n' "$result" >> "$work/results.tsv"
        fi
        first_failure=$job_status
    done
    return "$first_failure"
}

printf 'target\topt\tmutant\texit\n' > "$work/results.tsv"
tab=$(printf '\t')

verify_rep_rejections() {
    input=$1
    opt_level=$2
    # The original store form remains a valid input to the residue gate.
    if ! awk '
        /^_tl_stdlib_crypto_stack_scrub_stdlib_crypto_stack_scrub_block_bang:$/ { block=1 }
        /^ *\.(size|seh_endproc|globl)( |$)/ { block=0 }
        block && /^    rep stosq$/ { found=1 }
        END { exit !found }
    ' "$input"; then return; fi
    for mutation in unknown-count out-of-frame nonzero-value unknown-value unknown-destination wrong-slot changed-stack backwards missing-wipe \
        octal-count nondecimal-count octal-frame octal-offset octal-spill octal-reload octal-chunks overwritten-spill preserved-spill; do
        output="$work/opt$opt_level-rep-$mutation"
        mkdir -p "$output"
        awk -v mutation="$mutation" -v target="$NL_BOOTSTRAP_TARGET" '
            /^_tl_stdlib_crypto_stack_scrub_stdlib_crypto_stack_scrub_block_bang:$/ { block=1 }
            /^ *\.(size|seh_endproc|globl)( |$)/ { block=0 }
            block && mutation=="octal-frame" && /^    (subq|addq) \$[1-9][0-9]*, %rsp$/ {
                sub(/\$/,"$0"); mutated=1
            }
            block && /^    leaq [0-9]+\(%rsp\), %r[a-z0-9]+$/ && !array_reg {
                array_reg=$3
                if (mutation=="octal-offset") {
                    sub(/leaq /,"leaq 0"); mutated=1
                }
            }
            block && /^    rep stosq$/ {
                if (mutation=="unknown-count") print "    movq %r10, %rcx"
                if (mutation=="out-of-frame") print "    movl $2147483647, %ecx"
                if (mutation=="nonzero-value") print "    movl $1, %eax"
                if (mutation=="unknown-value") print "    movq %r10, %rax"
                if (mutation=="unknown-destination") print "    movq %r10, %rdi"
                if (mutation=="wrong-slot") print "    leaq (%rsp), %rdi"
                if (mutation=="changed-stack") print "    subq $8, %rsp"
                if (mutation=="backwards") print "    std"
                if (mutation=="octal-count") print "    movl $0102, %ecx"
                if (mutation=="nondecimal-count") print "    movl $0x66, %ecx"
                # 104 lies inside the emitted block fill but sorts below both
                # of its current starting offsets (8 and 16) as a string.
                if (mutation ~ /^(octal-spill|octal-reload|overwritten-spill|preserved-spill)$/) {
                    slot=(mutation=="overwritten-spill" ? "104" : "0")
                    print "    movq %rdi, " (mutation=="octal-spill" ? "0" : "") slot "(%rsp)"
                }
                if (mutation !~ /^(missing-wipe|octal-frame|octal-offset|octal-chunks)$/) mutated=1
                filled=1
            }
            block && filled && mutation=="octal-chunks" && /^    movl \$1, %(esi|edx)$/ {
                sub(/\$1,/,"$01,"); mutated=1
            }
            block && filled && mutation=="missing-wipe" && /^    callq? / {
                print "    nop"; mutated=1; next
            }
            block && filled && slot!="" && /^    callq? / {
                arg=(target ~ /windows/ ? "%rcx" : $2 ~ /^"/ ? array_reg : "%rdi")
                if (!arg) exit 1
                print "    movq " (mutation=="octal-reload" ? "0" : "") slot "(%rsp), " arg
                slot=""
            }
            { print }
            END { if (!mutated) exit 1 }
        ' "$input" > "$output/input.s"
        if [ "$mutation" = preserved-spill ]; then
            scripts/check-crypto-stack-scrub.sh "$output/input.s" "$output" "$NL_BOOTSTRAP_TARGET" "$opt_level" 0 > "$output/stdout" 2> "$output/stderr"
            continue
        fi
        if scripts/check-crypto-stack-scrub.sh "$output/input.s" "$output" "$NL_BOOTSTRAP_TARGET" "$opt_level" 0 > "$output/stdout" 2> "$output/stderr" ||
            ! grep -Fq 'unproved REP STOSQ reclaim interval: block' "$output/stderr"; then
            echo "unproved REP STOSQ was not rejected: target=$NL_BOOTSTRAP_TARGET opt=$opt_level mutation=$mutation" >&2
            exit 1
        fi
    done
}

for opt in 1 2; do
    "$COMPILER" test --batch "$work/inline-files.txt" \
        --stdlib-root "$ROOT/stdlib" --opt-level "$opt"
    # Stack-residue probes inspect and rewrite emitted stdlib crypto bodies at
    # opt 1 and 2 rather than linking against libstdlib.a.
    for build in production injected; do
        set --
        if [ "$build" = injected ]; then set -- --cfg test; fi
        "$COMPILER" compile tests/fixtures/crypto-aes/stack-residue.tl \
            --stdlib-root "$ROOT/stdlib" --no-prebuilt-stdlib \
            --target "$NL_BOOTSTRAP_TARGET" "$@" \
            --opt-level "$opt" -o "$work/opt$opt-$build.s"
    done
    verify_rep_rejections "$work/opt$opt-production.s" "$opt"
    # Keep fixture compilation serial. Independent assembly audits,
    # assembly, links and executions share the four probe slots.
    set --
    while IFS="$tab" read -r name phase expected; do
        case "$name" in ''|\#*) continue ;; esac
        case "$phase" in 0|[1-9]|1[0-7]|-[1-9]|-1[0-7]) ;; *) finish_probes "$@"; echo 'invalid residue mutant phase' >&2; exit 1 ;; esac
        case "$name" in *[!a-z0-9-]*) finish_probes "$@"; echo 'invalid residue mutant name' >&2; exit 1 ;; esac
        output="$work/opt$opt-$name"
        run_probe "$opt" "$name" "$phase" "$expected" > "$output.out" 2> "$output.err" &
        set -- "$@" "$!:$name"
        if [ "$#" -eq 4 ]; then
            finish_probes "$@"
            set --
        fi
    done < tests/fixtures/crypto-aes/stack-residue-mutants.tsv
    finish_probes "$@"
done
echo "crypto stack residue coverage: both native optimization levels and 68 pinned negative probes passed ($work)"
