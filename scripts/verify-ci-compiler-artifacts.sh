#!/usr/bin/env sh
set -eu
# Hermetic: no TYPELISP_* setting of the caller reaches the fixtures.
for _typelisp_var in $(env | sed -n 's/^\(TYPELISP_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$_typelisp_var"; done
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/scripts/lib-ci-compiler-artifact.sh"
work=${1:-$ROOT/target/exp/ci-compiler-artifact-selftest-$$}
case "$work" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) work="$ROOT/$work" ;;
esac
cica_owned "$ROOT" "$work"
[ ! -e "$work" ] || cica_fail 'fixture root must be fresh'
mkdir -p "$work"
CICA_SCRATCH=$work/scratch
mkdir "$CICA_SCRATCH"
: > "$work/results.jsonl"
record_result() { cica_jq -cn --arg n "$1" --arg s "$2" '{case:$n,status:$s}' >> "$work/results.jsonl"; }
# Run the production CLI with a synthetic, independently specified Actions
# context. No test-only bypass exists in its verifier or publisher. A lane
# job's attempt and lane come from fixture_attempt and fixture_lane.
fixture_attempt=2
fixture_lane=
fixture_env() {
    env GITHUB_ACTIONS=true GITHUB_EVENT_NAME=pull_request GITHUB_SHA="$commit" \
      GITHUB_WORKFLOW_SHA="$commit" GITHUB_RUN_ID=1234 GITHUB_RUN_ATTEMPT="$fixture_attempt" \
      GITHUB_REPOSITORY=owner/repo GITHUB_WORKFLOW_REF=owner/repo/.github/workflows/ci.yml@refs/pull/1/merge \
      GITHUB_EVENT_PATH="$work/event.json" TYPELISP_CI_LANE="$fixture_lane" "$@"
}
fixture_cli() { fixture_env "$ROOT/scripts/ci-compiler-artifact.sh" "$@"; }
source=$work/source
mkdir -p "$source/src" "$source/stdlib" "$source/tests/integration/manifest.d" "$source/scripts"
printf '(define (main) : i64 42)\n' > "$source/src/main.tl"
printf '; fixture stdlib\n' > "$source/stdlib/prelude.tl"
printf 'fixture\n' > "$source/tests/data.txt"
printf 'fixture|all|0,1,2|src/main.tl|42|-|-|-|-\n' > "$source/tests/integration/manifest.d/fixture.manifest"
printf '*.tl text eol=lf\n*.sh text eol=lf\n' > "$source/.gitattributes"
# A small gate table with the real role producers, and its lane assignment:
# linux-1 isolates build-invariance with its consumer; both hosts duplicate
# only the bootstrap; fixture-gate-c needs (is checked against) gate-b.
mkdir -p "$source/scripts/ci-gates.d" "$source/scripts/ci-affected-paths.d"
printf 'path\trequired\tadvisory\treason\n@always\t-\t-\tFixture map.\n' > "$source/scripts/ci-affected-paths.d/fixture.tsv"
write_fixture_gate() {
    _wfg_id=$1
    shift
    {
        printf 'id\tpriority\thosts\tlabel\tneeds\tcompiler\tmemory\tlocks\tcommand\tlinux_lane\twindows_lane\tinput_classes\tinput_reason\n'
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_wfg_id" "$@"
    } > "$source/scripts/ci-gates.d/$_wfg_id.tsv"
}
write_fixture_gate fixture-self-test 70 all 'fixture self-test' - - 256 - true linux-2 windows-2 - 'fixture self-test'
write_fixture_gate bootstrap-compiler 60 all 'bootstrap compiler' - - 256 - true 'linux-2+linux-1' 'windows-1+windows-2' 'compiler,stdlib,corpus' 'fixture bootstrap'
write_fixture_gate bootstrap-fixpoint 50 all 'bootstrap fixpoint' bootstrap-compiler - 256 - true 'linux-1+linux-2!' 'windows-1+windows-2!' 'compiler,stdlib,corpus' 'fixture fixpoint'
write_fixture_gate stage2-opt1-opt2-build-invariance 40 linux 'stage2 opt1/opt2 build-invariance' 'bootstrap-compiler,bootstrap-fixpoint' stage2 256 - true linux-1 - 'compiler,stdlib,corpus' 'fixture invariance'
write_fixture_gate fixture-opt2-cli 30 all 'fixture opt2 CLI' 'bootstrap-compiler,stage2-opt1-opt2-build-invariance@linux' stage2 256 - true linux-1 windows-2 'compiler,stdlib,corpus' 'fixture opt2 cli'
write_fixture_gate fixture-gate-b 20 all 'fixture gate b' bootstrap-compiler stage2 256 - true linux-2 windows-1 'compiler,stdlib,corpus' 'fixture gate b'
write_fixture_gate fixture-gate-c 10 all 'fixture gate c' 'bootstrap-compiler,fixture-gate-b' stage2 256 - true linux-2 windows-1 'compiler,stdlib,corpus' 'fixture gate c'
printf 'tool\thosts\tgates\tcheck\tinstall\n' > "$source/scripts/ci-host-tools.tsv"
cp "$ROOT/scripts/ci-compiler-artifacts.tsv" "$source/scripts/ci-compiler-artifacts.tsv"
cp "$ROOT/scripts/expand-integration-manifest.awk" "$source/scripts/expand-integration-manifest.awk"
CICA_ROOT=$ROOT
cica_recipes | cica_jq -r 'keys[]' > "$work/recipes"
# recipe_sourcing_gaps ROOT SORTED_RECIPES  ->  each lib that a listed recipe
# sources (`. ".../lib-X.sh"`, also inside `( … )`, `$( … )` or after
# `&&`/`||`/`;`, or `. (Join-Path ... 'lib-X.ps1')`) but the list omits: its
# edits would change the bootstrap without changing the envelope's recipe
# hashes.
recipe_sourcing_gaps() {
    while IFS= read -r _rsg_recipe; do
        sed -nE "s/^(.*[[:space:]({;&|])?\.[[:space:]].*[\"'\/](lib-[A-Za-z0-9_-]+\.(sh|ps1))[\"')].*$/scripts\/\2/p" \
            "$1/$_rsg_recipe"
    done < "$2" | LC_ALL=C sort -u | LC_ALL=C comm -23 - "$2"
}
LC_ALL=C sort "$work/recipes" > "$work/recipes.sorted"
recipe_sourcing_gaps "$ROOT" "$work/recipes.sorted" > "$work/recipe-gaps"
[ ! -s "$work/recipe-gaps" ] || cica_fail "recipes omit sourced libs: $(tr '\n' ' ' < "$work/recipe-gaps")"
record_result recipes-close-over-sourced-libs pass
grep -vx scripts/lib-ci-local.sh "$work/recipes.sorted" > "$work/recipes-without-local"
[ "$(recipe_sourcing_gaps "$ROOT" "$work/recipes-without-local")" = scripts/lib-ci-local.sh ] ||
    cica_fail 'a recipe list omitting a sourced lib was accepted'
record_result recipes-omitting-sourced-lib rejected
# ci-lane.sh sources lib-self-compile.sh only inside `$( . … )`.
grep -vx scripts/lib-self-compile.sh "$work/recipes.sorted" > "$work/recipes-without-self-compile"
[ "$(recipe_sourcing_gaps "$ROOT" "$work/recipes-without-self-compile")" = scripts/lib-self-compile.sh ] ||
    cica_fail 'a recipe list omitting a lib sourced in a command substitution was accepted'
record_result recipes-omitting-substitution-sourced-lib rejected
while IFS= read -r recipe; do cp "$ROOT/$recipe" "$source/$recipe"; done < "$work/recipes"
git init -q "$source"
git -C "$source" add .
git -C "$source" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm fixture
commit=$(git -C "$source" rev-parse HEAD)
tree=$(git -C "$source" rev-parse 'HEAD^{tree}')
source_real=$(CDPATH= cd -- "$source" && pwd -P)
cica_jq -nS --arg h "$commit" '{repository:{full_name:"owner/repo"},pull_request:{head:{sha:$h}}}' > "$work/event.json"
CICA_ROOT=$source
# Legacy golden vector, independently checked against the recovered #6883 helper.
golden=$(ci_compiler_artifact_key 1111111111111111111111111111111111111111111111111111111111111111 2222222222222222222222222222222222222222 linux linux-x86_64 '{root}' src,stdlib stdlib,src linux,unix 2 none baseline 'compile src/main.tl' 3333333333333333333333333333333333333333333333333333333333333333 compiler-assembly)
[ "$golden" = 5ece1550f75aff6115c39ab8301dc7ddc2e45bf953641f0658a63b4988d1919e ] || cica_fail 'legacy key changed'
record_result legacy-key-vector pass
cica_jq -nS '{producer_sha256:("1"*64),producer_identity:("2"*40),host:"linux",target:"linux-x86_64",cwd:"{root}",source_roots:"src,stdlib",stdlib_roots:"stdlib,src",cfg:"linux,unix",opt_level:"2",profile:"none",environment:"baseline",argv:"compile src/main.tl",source_set_sha256:("3"*64),output_kind:"compiler-assembly"}' > "$work/golden-fields.json"
[ "$(cica_key_json "$work/golden-fields.json")" = "$golden" ] || cica_fail 'JSON field key differs from canonical key'
record_result legacy-key-json-framing pass
# Two checkouts of one tree can have different raw source manifests. Each
# host must derive its own raw expected bytes rather than normalize oracles.
git -c core.autocrlf=false clone -q --no-hardlinks "$source" "$work/lf-checkout"
git -c core.autocrlf=true clone -q --no-hardlinks "$source" "$work/crlf-checkout"
CICA_ROOT=$work/lf-checkout
cica_sources > "$work/lf.sources"
CICA_ROOT=$work/crlf-checkout
cica_sources > "$work/crlf.sources"
if cmp -s "$work/lf.sources" "$work/crlf.sources"; then cica_fail 'cross-checkout fixture did not produce distinct bytes'; fi
[ "$(git -C "$work/lf-checkout" rev-parse 'HEAD^{tree}')" = "$(git -C "$work/crlf-checkout" rev-parse 'HEAD^{tree}')" ] || cica_fail 'fixture tree changed'
record_result cross-checkout-exact-bytes pass
CICA_ROOT=$source
cica_sources > "$work/sources"
# Exercise both coreutils output markers on every host. Fixture source files
# are LF bytes, so text and binary mode must give identical provenance.
real_sha=$(command -v sha256sum)
for mode in b t; do
    mkdir "$work/sha-$mode"
    cat > "$work/sha-$mode/sha256sum" <<EOF
#!/usr/bin/env sh
exec "$real_sha" -$mode "\$@"
EOF
    chmod +x "$work/sha-$mode/sha256sum"
    (PATH="$work/sha-$mode:$PATH"; export PATH; cica_sources) > "$work/source-mode-$mode"
    cmp -s "$work/sources" "$work/source-mode-$mode" || cica_fail 'coreutils digest marker changed source identity'
    record_result "source-sha256-marker-$mode" pass
done
mkdir "$work/missing-authorities"
if (CICA_ROOT=$work/missing-authorities; cica_inventory) > "$work/missing-inventory.stdout" 2> "$work/missing-inventory.stderr"; then cica_fail 'missing inventory accepted'; fi
record_result missing-inventory rejected
if (CICA_ROOT=$work/missing-authorities; cica_recipes) > "$work/missing-recipes.stdout" 2> "$work/missing-recipes.stderr"; then cica_fail 'missing recipes accepted'; fi
record_result missing-recipes rejected
cica_inventory > "$work/inventory.json"
cica_recipes > "$work/recipe-hashes.json"
# Stand-in producer executes only the --version/--producer-identity protocol.
# Its version is the real CLI format; fixture payloads are never executed.
mkdir -p "$source/target/bootstrap-fixpoint"
cat > "$source/target/bootstrap-fixpoint/stage2" <<EOF
#!/usr/bin/env sh
case "\$1" in
  --version) printf '%s\\n' 'typelisp $commit built unknown' ;;
  --producer-identity) printf '%s\\n' '$tree' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$source/target/bootstrap-fixpoint/stage2"
printf 'fixture assembly\n' > "$source/target/bootstrap-fixpoint/stage3.s"
printf 'stage2\n' > "$source/target/bootstrap-fixpoint/stage2.s"
printf 'fallback stage4\n' > "$source/target/bootstrap-fixpoint/stage4.s"
printf 'disk probe assembly\n' > "$source/target/bootstrap-fixpoint/stage3-disk.s"
for stage in stage3 stage4; do
    case "$stage" in
      stage3) set -- stage2.s stage3.s ;;
      stage4) set -- stage3.s stage4.s stage3-disk.s ;;
    esac
    for mode in b t; do
        (PATH="$work/sha-$mode:$PATH"; export PATH; cica_bootstrap_assembly_proof "$stage" full) > "$work/assembly-proof.json"
        for assembly do
            file=$source/target/bootstrap-fixpoint/$assembly
            cica_jq -e --arg f "$assembly" --arg h "$(cica_sha "$file")" --argjson n "$(wc -c < "$file")" --argjson count "$#" \
                'length==$count and .[$f]=={sha256:$h,bytes:$n}' "$work/assembly-proof.json" >/dev/null || cica_fail 'assembly proof changed'
        done
        record_result "assembly-proof-$stage-sha256-marker-$mode" pass
    done
done
for lane in linux-2 windows-2; do
    [ "$(ci_bootstrap_parity_mode local "$lane")" = full ] || cica_fail 'local parity mode changed'
done
record_result local-envelope-requires-full-parity pass

# build_lane HOST LANE ATTEMPT VARIANT: reuse the real recording path, then
# carry its complete version into an independently constructed draft that the
# production CLI seals, as the lane's job would after ci-verify.sh --gates.
# VARIANT base, other-seed, other-payload, other-seed-payload, timestamp
# (only the Windows COFF TimeDateStamp differs), missing-gate, missing-oracle
# or extra-gate (the receipt's plan differs from the assignment closure).
# Every other lane's bootstrap transport receipt is "built"; exported packs
# the fixture set for the sibling (exported-rebuilt exports a set of other
# contents), and transported consumes it with a passing proof row (-tampered
# names another digest, -stage3-mismatch also differs in stage3.s,
# -missing-proof has no proof row).
build_lane() {
    host=$1 lane=$2 attempt=$3 variant=$4
    parity_mode=full
    case "$lane" in linux-2 | windows-2) parity_mode=sibling ;; esac
    CICA_HOST=$host
    case $host in linux) cfg='["linux","unix","target-linux","os-linux"]'; ext= ;; windows) cfg='["windows","target-windows","os-windows"]'; ext=.exe ;; esac
    dir=$source/target/lanes/$lane-a$attempt-$variant
    inputs=$source_real/target/lanes/$lane-a$attempt-$variant-inputs
    mkdir -p "$dir/draft/roles/bootstrap-converged/payload" "$dir/draft/lane" "$inputs"
    fixture_attempt=$attempt fixture_lane=$lane
    GITHUB_ACTIONS=true GITHUB_EVENT_NAME=pull_request GITHUB_SHA=$commit GITHUB_WORKFLOW_SHA=$commit \
      GITHUB_RUN_ID=1234 GITHUB_RUN_ATTEMPT=$attempt GITHUB_REPOSITORY=owner/repo \
      GITHUB_WORKFLOW_REF=owner/repo/.github/workflows/ci.yml@refs/pull/1/merge GITHUB_EVENT_PATH=$work/event.json \
      TYPELISP_CI_LANE=$lane cica_context github > "$dir/draft/context.json"
    owned=$(ci_gates_load "$source/scripts/ci-gates.d" | awk -F '\t' -v c="$([ "$host" = linux ] && echo 10 || echo 11)" -v l="$lane" '{ split($c, p, "+"); if (p[1] == l) print $1; for (i = 2; i <= length(p); i++) { t = p[i]; sub(/!$/, "", t); if (t == l && t != p[i]) print $1 } }' | paste -sd, -)
    "$source/scripts/ci-verify.sh" --list-gates "$host" --gates "$owned" | sed 1d | cut -f 1 > "$dir/draft/lane/plan.txt"
    printf '%s\n' "$owned" | tr ',' '\n' > "$work/requested"
    case $variant in
      missing-gate) drop=fixture-gate-c ;;
      missing-oracle) drop=fixture-gate-b ;;
      *) drop= ;;
    esac
    if [ -n "$drop" ]; then
        grep -vxF "$drop" "$dir/draft/lane/plan.txt" > "$work/plan" || :; cp "$work/plan" "$dir/draft/lane/plan.txt"
        grep -vxF "$drop" "$work/requested" > "$work/requested-kept" || :; cp "$work/requested-kept" "$work/requested"
    fi
    if [ "$variant" = extra-gate ]; then
        printf 'fixture-unassigned-gate\n' >> "$dir/draft/lane/plan.txt"
        printf 'fixture-unassigned-gate\n' >> "$work/requested"
    fi
    LC_ALL=C sort -u "$work/requested" > "$dir/draft/lane/requested.txt"
    { printf 'id\tstatus\telapsed_s\n'; sed 's/$/	0	1/' "$dir/draft/lane/plan.txt"; } > "$inputs/results.tsv"
    { printf 'gate\tcase_or_chunk\tphase\telapsed_ms\texit\thost\n'
      printf 'ungated\tcompiler-envelope\tartifact-init\t10\t0\t%s\n' "$host"
      while IFS= read -r id; do
          label=
          [ ! -f "$source/scripts/ci-gates.d/$id.tsv" ] || label=$(awk -F '\t' -v id="$id" '$1 == id { print $4 }' "$source/scripts/ci-gates.d/$id.tsv")
          printf '%s\tall\tgate\t1000\t0\t%s\n%s\tchunk-0\tcompile\t400\t0\t%s\n' "${label:-$id}" "$host" "${label:-$id}" "$host"
      done < "$dir/draft/lane/plan.txt"
      if [ "$parity_mode" = full ] && [ "$variant" != missing-parity-timing ]; then
          printf 'bootstrap fixpoint\tstage2\tparity\t500\t0\t%s\n' "$host"
      fi
      case $variant in
        transported | transported-tampered | transported-stage3-mismatch)
          printf 'bootstrap compiler\tstage3\ttransported-proof\t300\t0\t%s\n' "$host" ;;
      esac
      printf 'CI verification\tall\tpartial-verification\t%s\t0\t%s\n' "$((5000 + attempt))" "$host"; } > "$inputs/timing.tsv"
    cp "$work/sources" "$dir/draft/source-set.sha256"
    sibling=$host-1
    [ "$lane" != "$host-1" ] || sibling=$host-2
    mkdir -p "$source/target/ci-bootstrap-transport"
    case $variant in
      exported) printf 'exported\t%s\t%s\n' "$sibling" "$transport_set" ;;
      exported-rebuilt) printf 'exported\t%s\t%s\n' "$sibling" "$(printf 'rebuilt bootstrap set\n' | ci_compiler_artifact_sha256_stdin)" ;;
      transported | transported-stage3-mismatch | transported-missing-proof) printf 'transported\t%s\t%s\n' "$sibling" "$transport_set" ;;
      transported-tampered) printf 'transported\t%s\t%s\n' "$sibling" "$(printf 'tampered\n' | ci_compiler_artifact_sha256_stdin)" ;;
      *) printf 'built\t-\t-\n' ;;
    esac > "$source/target/ci-bootstrap-transport/receipt.tsv"
    tool_version=fixture
    [ "$variant" != other-toolchain-payload ] || tool_version=fixture-newer-image
    cica_jq -nS --arg v "$tool_version" '{as:{sha256:("7"*64),version:$v},ld:{sha256:("7"*64),version:$v},clang:{sha256:("7"*64),version:$v},"lld-link":{sha256:("7"*64),version:$v}}' > "$dir/draft/toolchain.json"
    fixture_cli record "$source" "$dir" "$host" stage3 "$source/target/bootstrap-fixpoint/stage2" compile "$source/src/main.tl" -o "$source/target/bootstrap-fixpoint/stage3.s" --target linux-x86_64 --cfg linux --cfg unix --cfg target-linux --cfg os-linux --cfg compiler-build-identity --cfg embedded-stdlib-tlci --stdlib-root "$source/src" --opt-level 2 --no-prebuilt-stdlib
    for payload in compiler previous-stage; do
        file=$dir/draft/roles/bootstrap-converged/payload/$payload
        dd if=/dev/zero of="$file" bs=128 count=1 2>/dev/null
        if [ "$host" = linux ]; then
            printf '\177ELF\002' | dd of="$file" bs=1 conv=notrunc 2>/dev/null
            printf '\076\000' | dd of="$file" bs=1 seek=18 conv=notrunc 2>/dev/null
        else
            printf 'MZ' | dd of="$file" bs=1 conv=notrunc 2>/dev/null
            printf '\100\000\000\000' | dd of="$file" bs=1 seek=60 conv=notrunc 2>/dev/null
            printf 'PE\000\000\144\206' | dd of="$file" bs=1 seek=64 conv=notrunc 2>/dev/null
        fi
    done
    compiler=$dir/draft/roles/bootstrap-converged/payload/compiler
    # The fixture PE header starts at 64 (e_lfanew): timestamp changes its
    # COFF TimeDateStamp (bytes 72-75), and coff-before/after change one
    # header byte beside it (NumberOfSections, PointerToSymbolTable).
    case $variant in
      other-payload | other-seed-payload | other-toolchain-payload) printf X | dd of="$compiler" bs=1 seek=100 conv=notrunc 2>/dev/null ;;
      timestamp) printf '\001\002\003\004' | dd of="$compiler" bs=1 seek=72 conv=notrunc 2>/dev/null ;;
      coff-before) printf '\001' | dd of="$compiler" bs=1 seek=71 conv=notrunc 2>/dev/null ;;
      coff-after) printf '\001' | dd of="$compiler" bs=1 seek=76 conv=notrunc 2>/dev/null ;;
    esac
    seed='{"sha256":"4444444444444444444444444444444444444444444444444444444444444444","identity":"5555555555555555555555555555555555555555"}'
    case $variant in
      other-seed | other-seed-payload) seed='{"sha256":"8888888888888888888888888888888888888888888888888888888888888888","identity":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}' ;;
    esac
    # The lane's ci-verify-*.path handoffs name exact copies of the payloads.
    cp "$compiler" "$inputs/compiler"
    cp "$dir/draft/roles/bootstrap-converged/payload/previous-stage" "$inputs/previous-stage"
    printf '%s\n' "$inputs/compiler" > "$source/target/ci-verify-stage2.path"
    printf '%s\n' "$inputs/previous-stage" > "$source/target/ci-verify-stage1.path"
    cica_generated > "$work/generated-paths"
    while IFS= read -r generated; do
        mkdir -p "$dir/draft/roles/bootstrap-converged/generated/$(dirname -- "$generated")"
        case $generated in
          */git-hash.txt) printf %s "$commit" ;;
          */tree-hash.txt) printf %s "$tree" ;;
          *) printf '%s\n' "fixture $generated" ;;
        esac > "$dir/draft/roles/bootstrap-converged/generated/$generated"
    done < "$work/generated-paths"
    cica_roles "$dir/draft/lane/plan.txt" > "$work/host-roles"
    while IFS= read -r role; do
        base=$dir/draft/roles/$role
        mkdir -p "$base"
        cp "$work/sources" "$base/source-set.sha256"
        if [ "$role" = bootstrap-converged ]; then
            cica_jq -nS --arg c "$commit" --arg t "$tree" --argjson cfg "$cfg" --arg ext "$ext" --slurpfile r "$dir/draft/records/stage3.json" '
              {argv:(["{root}/target/bootstrap-fixpoint/stage2"+$ext,"compile",$r[0].argv[2],"-o","{root}/target/bootstrap-fixpoint/stage3.s","--target",(if $ext=="" then "linux" else "windows" end)+"-x86_64"] + [$cfg[]|"--cfg",.] + ["--cfg","compiler-build-identity","--cfg","embedded-stdlib-tlci","--stdlib-root","{root}/src","--opt-level","2","--no-prebuilt-stdlib"]),producer_version:$r[0].producer_version,producer_sha256:$r[0].producer_sha256,producer_identity:$t,compiled_output:$r[0].compiled_output}' > "$work/record.json"
            assembly_sha=$(cica_sha "$source/target/bootstrap-fixpoint/stage3.s")
            case "$variant" in
                stage2-producer-mismatch)
                    cica_jq -S '.producer_sha256=("a"*64)' "$work/record.json" > "$work/stage3-modified.json"
                    mv "$work/stage3-modified.json" "$work/record.json" ;;
                stage3-assembly-mismatch | transported-stage3-mismatch)
                    assembly_sha=$(printf 'other assembly\n' | ci_compiler_artifact_sha256_stdin)
                    cica_jq -S --arg h "$assembly_sha" '.compiled_output.sha256=$h' "$work/record.json" > "$work/stage3-modified.json"
                    mv "$work/stage3-modified.json" "$work/record.json" ;;
            esac
            cica_jq -nS --arg h "$assembly_sha" --arg t "$tree" --arg p "$(cica_jq -r .producer_sha256 "$work/record.json")" --argjson n "$(wc -c < "$source/target/bootstrap-fixpoint/stage3.s")" --argjson seed "$seed" --arg parity "$parity_mode" --arg variant "$variant" '
              {selected_stage:"stage3",fixpoint_pair:["stage2.s","stage3.s"],output_identity:$t,seed:$seed,input_producer_sha256:$p,parity_mode:$parity,
               "stage2.s":{sha256:$h,bytes:$n},"stage3.s":{sha256:$h,bytes:$n},compile_receipt:{path:"{root}/target/bootstrap-fixpoint/stage3.s",sha256:$h,bytes:$n}}
               + (if $variant!="missing-parity-artifact" then {route:{kind:"embedded-strict",cwd:"{root}/target/bootstrap-fixpoint",stdlib_roots:"{root}/src"}} else {} end)' > "$work/proof.json"
        else
            mkdir -p "$base/payload" "$base/inventory"
            printf 'fixture reference\n' > "$base/payload/reference.s"
            cica_corpus > "$base/inventory/corpus.txt"
            parent=$dir/draft/roles/bootstrap-converged/manifest.json
            cica_jq -nS --arg c "$commit" --arg t "$tree" --argjson cfg "$cfg" --arg p "$(cica_sha "$dir/draft/roles/bootstrap-converged/payload/compiler")" '
              {argv:(["{root}/target/bootstrap-fixpoint/stage3","compile","--batch","{root}/target/build-invariance/batches/opt2-built/opt1/chunks/entries.0000.txt","--target","linux-x86_64"]+[$cfg[]|"--cfg",.]+["--backend-mode","scalar","--opt-level","1","--stdlib-root","stdlib","--stdlib-root","src","--no-prebuilt-stdlib"]),producer_version:("typelisp "+$c+" built unknown"),producer_sha256:$p,producer_identity:$t}' > "$work/record.json"
            cica_jq -nS --slurpfile b "$parent" --slurpfile r "$work/record.json" --arg h "$(cica_sha "$base/payload/reference.s")" '
              {compared_output_sha256:$h,input_producer_sha256:$r[0].producer_sha256,seed:$b[0].proof.seed,parent_provenance_key:$b[0].provenance_key,batch_manifest:"src/main.tl|{root}/target/build-invariance/compare/opt2-built/selfhost_main_opt1.s\n"}' > "$work/proof.json"
        fi
        cica_jq -S '.+{variables_sha256:("6"*64),wrapper:[]}' "$work/record.json" > "$work/record-complete.json"
        cica_jq -S --arg role "$role" --slurpfile r "$work/record-complete.json" '
          .invocation_record=$r[0] | if $role=="bootstrap-converged" then .stage3_disk_record=$r[0] else . end' \
          "$work/proof.json" > "$work/proof-complete.json"
        mv "$work/proof-complete.json" "$work/proof.json"
        cica_files "$base" | cica_jq -S 'del(."source-set.sha256")' > "$work/files.json"
        cica_jq -cnS --arg c "$commit" --slurpfile r "$work/record.json" --slurpfile tools "$dir/draft/toolchain.json" --slurpfile p "$work/proof.json" --slurpfile f "$work/files.json" --slurpfile recipes "$work/recipe-hashes.json" '
          {producer_commit:$c,producer_version:$r[0].producer_version,toolchain:$tools[0],seed:$p[0].seed,recipes:$recipes[0],variables_sha256:("6"*64),resource_wrapper:[],generated_inputs:($f[0]|with_entries(select(.key|startswith("generated/"))))}' > "$work/environment.json"
        cica_jq -nS --arg role "$role" --arg host "$host" --arg s "$(cica_sha "$work/sources")" --arg e "$(cat "$work/environment.json")" --slurpfile r "$work/record.json" '
          $r[0].argv as $a | {producer_sha256:$r[0].producer_sha256,producer_identity:$r[0].producer_identity,host:$host,target:($host+"-x86_64"),cwd:"{root}",source_roots:"src,stdlib,tests",stdlib_roots:(if $role=="bootstrap-converged" then "{root}/src" else "stdlib,src" end),cfg:([range(0;$a|length) as $i|select($a[$i]=="--cfg")|$a[$i+1]]|join(",")),opt_level:(if $role=="bootstrap-converged" then "2" else "1" end),profile:"none",environment:$e,argv:($a|tojson),source_set_sha256:$s,output_kind:(if $role=="bootstrap-converged" then "compiler-binary" else "compiler-assembly" end)}' > "$work/fields.json"
        cica_jq -nS --arg role "$role" --arg key "$(cica_key_json "$work/fields.json")" --slurpfile c "$dir/draft/context.json" --slurpfile f "$work/fields.json" --slurpfile files "$work/files.json" --slurpfile p "$work/proof.json" --slurpfile i "$work/inventory.json" \
          '{schema:4,contract:"ci-compiler-artifact",role:$role,context:$c[0],fields:$f[0],provenance_key:$key,files:$files[0],proof:$p[0],inventory:$i[0],packaging_ms:0}' > "$base/manifest.json"
    done < "$work/host-roles"
    fixture_cli seal "$source" "$dir" "$host" "$inputs/results.tsv" "$inputs/timing.tsv" > "$dir.output"
    fixture_attempt=2 fixture_lane=
}
# jobs_json OUT NAME|ATTEMPT|CONCLUSION|STARTED|COMPLETED|RUNNER... (CONCLUSION
# in_progress: a job still running, with no conclusion or completion time)
jobs_json() {
    _jj_out=$1; shift
    printf '%s\n' "$@" | cica_jq -RsS --arg h "$commit" 'split("\n")|map(select(length>0)|split("|")|
      {name:.[0],run_id:1234,run_attempt:(.[1]|tonumber),head_sha:$h,status:"completed",conclusion:.[2],started_at:.[3],completed_at:.[4],runner_name:.[5]}|
      if .conclusion=="in_progress" then .status="in_progress"|.conclusion=null|.completed_at=null else . end)|{jobs:.}' > "$_jj_out"
}
# artifacts_json OUT NAME|CREATED[|ID]...
artifacts_json() {
    _aj_out=$1; shift
    printf '%s\n' "$@" | cica_jq -RsS --arg h "$commit" 'split("\n")|map(select(length>0)|split("|")|
      {name:.[0],expired:false,workflow_run:{id:1234,head_sha:$h},digest:("sha256:"+("9"*64)),created_at:.[1]}+(if .[2] then {id:(.[2]|tonumber)} else {} end))|{artifacts:.}' > "$_aj_out"
}
transport_set=$(printf 'fixture bootstrap set\n' | ci_compiler_artifact_sha256_stdin)
T0=2026-10-27T00:00:00Z T5=2026-10-27T00:00:05Z T10=2026-10-27T00:00:10Z
T20=2026-10-27T00:20:00Z T25=2026-10-27T00:20:05Z T30=2026-10-27T00:20:10Z
envelope() { printf 'ci-stage-envelope-%s-r1234-a%s' "$1" "$2"; }
for spec in linux:linux-1 linux:linux-2 windows:windows-1 windows:windows-2; do
    build_lane "${spec%%:*}" "${spec#*:}" 2 base
done
for lane in linux-1 linux-2 windows-1 windows-2; do
    host=${lane%-*}
    dir=$source/target/lanes/$lane-a2-base
    jobs_json "$work/$lane.jobs.json" "CI lane $lane|2|success|$T0|$T10|runner-$lane"
    artifacts_json "$work/$lane.artifacts.json" "$(envelope "$lane" 2)|$T5"
    fixture_cli verify "$source" "$dir/complete" "$host" "$(cica_sha "$dir/complete/bundle.json")" "$work/$lane.jobs.json" "$work/$lane.artifacts.json" "$lane" 2 > "$work/$lane.result.json"
    record_result "complete-$lane-real-version-record-seal-readback" pass
done

# The rare fallback must remain admissible too: stage3 produces stage4,
# stage3.s equals stage4.s, and stage2's disk probe equals its strict compile.
CICA_HOST=windows
fallback=$source/target/windows-fallback
cp -R "$source/target/lanes/windows-1-a2-base/complete" "$fallback"
m=$fallback/roles/bootstrap-converged/manifest.json
cica_jq -S '
  .fields.argv|=(fromjson|.[0]="{root}/target/bootstrap-fixpoint/stage3.exe"|.[4]="{root}/target/bootstrap-fixpoint/stage4.s"|tojson) |
  .fields.producer_sha256=("b"*64) | .proof.input_producer_sha256=.fields.producer_sha256 |
  .proof.selected_stage="stage4" | .proof.fixpoint_pair=["stage3.s","stage4.s"] |
  .proof["stage4.s"]=.proof["stage3.s"] | .proof["stage3-disk.s"]=.proof["stage3.s"] |
  .proof.compile_receipt.path="{root}/target/bootstrap-fixpoint/stage4.s" |
  .proof.invocation_record.argv=(.fields.argv|fromjson) | .proof.invocation_record.compiled_output=.proof.compile_receipt |
  .proof.invocation_record.producer_sha256=.fields.producer_sha256' "$m" > "$work/fallback-manifest.json"
cica_jq -S .fields "$work/fallback-manifest.json" > "$work/fallback-fields.json"
cica_jq -S --arg key "$(cica_key_json "$work/fallback-fields.json")" '.provenance_key=$key' "$work/fallback-manifest.json" > "$m"
cica_files "$fallback" > "$work/fallback-files.json"
cica_jq -S --arg h "$(cica_sha "$m")" --slurpfile f "$work/fallback-files.json" '.roles["bootstrap-converged"]=$h|.files=$f[0]' "$fallback/bundle.json" > "$work/fallback-bundle.json"
mv "$work/fallback-bundle.json" "$fallback/bundle.json"
fixture_cli verify "$source" "$fallback" windows "$(cica_sha "$fallback/bundle.json")" "$work/windows-1.jobs.json" "$work/windows-1.artifacts.json" windows-1 2 > "$work/windows-fallback.result.json"
record_result complete-stage4-fallback pass
# Rebinding simulates a semantically substituted but internally hash-consistent
# bundle. The expected digest is supplied independently, exactly as a job output.
rebind_files() {
    cica_files "$case_dir" > "$work/files-rebound.json"
    cica_jq -S --slurpfile f "$work/files-rebound.json" '.files=$f[0]' "$case_dir/bundle.json" > "$work/bundle-rebound.json"
    mv "$work/bundle-rebound.json" "$case_dir/bundle.json"
}
rebind() {
    m=$case_dir/roles/bootstrap-converged/manifest.json
    cica_jq -S .fields "$m" > "$work/changed-fields.json"
    cica_jq -S --arg key "$(cica_key_json "$work/changed-fields.json")" '.provenance_key=$key' "$m" > "$work/changed.json"
    mv "$work/changed.json" "$m"
    cica_jq -S --arg h "$(cica_sha "$m")" '.roles["bootstrap-converged"]=$h' "$case_dir/bundle.json" > "$work/bundle-roles.json"
    mv "$work/bundle-roles.json" "$case_dir/bundle.json"
    rebind_files
}
for name in missing-stage4-disk-probe mismatched-stage4-disk-probe; do
    case_dir=$source/target/negative-$name
    cp -R "$fallback" "$case_dir"
    m=$case_dir/roles/bootstrap-converged/manifest.json
    case $name in
      missing-stage4-disk-probe) filter='del(.proof["stage3-disk.s"])' ;;
      mismatched-stage4-disk-probe) filter='.proof["stage3-disk.s"].bytes+=1' ;;
    esac
    cica_jq -S "$filter" "$m" > "$work/changed.json"
    mv "$work/changed.json" "$m"
    rebind
    if fixture_cli verify "$source" "$case_dir" windows "$(cica_sha "$case_dir/bundle.json")" "$work/windows-1.jobs.json" "$work/windows-1.artifacts.json" windows-1 2 > "$work/$name.stdout" 2> "$work/$name.stderr"; then
        cica_fail "accepted negative fixture: $name"
    fi
    grep -q 'fixpoint/parity proof incomplete' "$work/$name.stderr"
    record_result "$name" rejected
done
CICA_HOST=linux
for name in identity producer-digest version-commit target cfg opt profile source-set inventory seed partial-fixpoint path-escape absolute-path corrupt-payload untrusted-root attempt-N-minus-1 producer-N-minus-1 producer-head failed-producer artifact-run old-artifact duplicate-artifact expired-artifact extra-payload missing-role partial-publication missing-payload symlink-escape unsafe-extra-file unsafe-extra-tab absent-fixpoint-proof invocation-receipt-substitution \
    wrong-lane lane-rerun-not-copied lane-failed-gate lane-unplanned-result lane-request-outside-plan lane-handoff-substitution lane-missing-timing lane-missing-receipt \
    lane-missing-checkout lane-relative-checkout missing-route wrong-route-kind wrong-route-cwd wrong-route-stdlib-roots; do
    case_dir=$source/target/negative-$name
    cp -R "$source/target/lanes/linux-1-a2-base/complete" "$case_dir"
    cp "$work/linux-1.jobs.json" "$work/jobs-$name.json"
    cp "$work/linux-1.artifacts.json" "$work/artifacts-$name.json"
    verify_lane=linux-1
    filter=
    lane_edit=
    case $name in
      identity) filter='.fields.producer_identity=("e"*40)' ;;
      producer-digest) filter='.fields.producer_sha256=("f"*64)' ;;
      version-commit) filter='.fields.environment|=(fromjson|.producer_version="typelisp wrong built unknown"|tojson)' ;;
      target) filter='.fields.target="windows-x86_64"' ;;
      cfg) filter='.fields.cfg="wrong"' ;;
      opt) filter='.fields.opt_level="0"' ;;
      profile) filter='.fields.profile="profile"' ;;
      source-set) filter='.fields.source_set_sha256=("f"*64)' ;;
      inventory) filter='.inventory["scripts/ci-gates.d/bootstrap-compiler.tsv"]=("f"*64)' ;;
      seed) filter='.proof.seed.sha256=("f"*64)' ;;
      partial-fixpoint) filter='.proof["stage2.s"].sha256=("f"*64)' ;;
      path-escape) filter='.files["../outside"]={sha256:("f"*64),bytes:1}' ;;
      absolute-path) filter='.files["/outside"]={sha256:("f"*64),bytes:1}' ;;
      corrupt-payload) printf corrupt >> "$case_dir/roles/bootstrap-converged/payload/compiler" ;;
      untrusted-root) printf ' ' >> "$case_dir/bundle.json" ;;
      attempt-N-minus-1) cica_jq -S '.context.attempt=1' "$case_dir/bundle.json" > "$work/changed.json"; mv "$work/changed.json" "$case_dir/bundle.json" ;;
      producer-N-minus-1) cica_jq -S '.jobs[0].run_attempt=1' "$work/jobs-$name.json" > "$work/changed.json"; mv "$work/changed.json" "$work/jobs-$name.json" ;;
      producer-head) cica_jq -S '.jobs[0].head_sha=("f"*40)' "$work/jobs-$name.json" > "$work/changed.json"; mv "$work/changed.json" "$work/jobs-$name.json" ;;
      failed-producer) cica_jq -S '.jobs[0].conclusion="failure"' "$work/jobs-$name.json" > "$work/changed.json"; mv "$work/changed.json" "$work/jobs-$name.json" ;;
      artifact-run) cica_jq -S '.artifacts[0].workflow_run.id=1233' "$work/artifacts-$name.json" > "$work/changed.json"; mv "$work/changed.json" "$work/artifacts-$name.json" ;;
      old-artifact) cica_jq -S '.artifacts[0].created_at="2026-10-26T23:59:59Z"' "$work/artifacts-$name.json" > "$work/changed.json"; mv "$work/changed.json" "$work/artifacts-$name.json" ;;
      duplicate-artifact) cica_jq -S '.artifacts += .artifacts' "$work/artifacts-$name.json" > "$work/changed.json"; mv "$work/changed.json" "$work/artifacts-$name.json" ;;
      expired-artifact) cica_jq -S '.artifacts[0].expired=true' "$work/artifacts-$name.json" > "$work/changed.json"; mv "$work/changed.json" "$work/artifacts-$name.json" ;;
      unsafe-extra-tab) tab=$(printf '\t'); printf extra > "$case_dir/zz${tab}unexpected" ;;
      unsafe-extra-file) printf extra > "$case_dir/zz:unexpected" ;;
      absent-fixpoint-proof) filter='del(.proof["stage2.s"],.proof["stage3.s"],.proof.compile_receipt.sha256,.proof.compile_receipt.bytes)' ;;
      invocation-receipt-substitution) filter='.proof.invocation_record.compiled_output.sha256=("f"*64)' ;;
      missing-route) filter='del(.proof.route)' ;;
      wrong-route-kind) filter='.proof.route.kind="disk"' ;;
      wrong-route-cwd) filter='.proof.route.cwd="{root}"' ;;
      wrong-route-stdlib-roots) filter='.proof.route.stdlib_roots="{root}/stdlib"' ;;
      extra-payload) printf extra > "$case_dir/roles/bootstrap-converged/payload/extra" ;;
      missing-role) cica_jq -S '.roles={}' "$case_dir/bundle.json" > "$work/changed.json"; mv "$work/changed.json" "$case_dir/bundle.json" ;;
      partial-publication) mkdir "$case_dir/uncommitted.publishing"; printf partial > "$case_dir/uncommitted.publishing/payload" ;;
      missing-payload) mv "$case_dir/roles/bootstrap-converged/payload/compiler" "$work/retained-missing-payload-compiler" ;;
      symlink-escape)
        case "$(uname -s)" in
          Linux*) ln -s "$work" "$case_dir/escape" ;;
          *) printf escape > "$case_dir/escape" ;;
        esac ;;
      # Lane binding: another lane's name and artifact; a later attempt that
      # really re-ran the job (not a copy) leaves this attempt's envelope stale.
      wrong-lane)
        verify_lane=linux-2
        jobs_json "$work/jobs-$name.json" "CI lane linux-2|2|success|$T0|$T10|runner-linux-2"
        artifacts_json "$work/artifacts-$name.json" "$(envelope linux-2 2)|$T5" ;;
      lane-rerun-not-copied)
        jobs_json "$work/jobs-$name.json" "CI lane linux-1|2|success|$T0|$T10|runner-linux-1" "CI lane linux-1|3|success|$T20|$T30|runner-other" ;;
      lane-failed-gate) lane_edit='NR == 2 { $2 = 1 }' lane_file=results.tsv ;;
      lane-unplanned-result) lane_edit='{ print } END { print "fixture-gate-b\t0\t1" }' lane_file=results.tsv ;;
      lane-request-outside-plan) lane_edit='{ print } END { print "fixture-gate-b" }' lane_file=requested.txt ;;
      lane-handoff-substitution) lane_edit='$1 == "converged" { $2 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff" }' lane_file=handoffs.tsv ;;
      lane-missing-timing) mv "$case_dir/lane/timing.tsv" "$work/retained-missing-timing.tsv"; rebind_files ;;
      lane-missing-receipt) mv "$case_dir/lane/results.tsv" "$work/retained-missing-results.tsv"; rebind_files ;;
      lane-missing-checkout) mv "$case_dir/lane/checkout.txt" "$work/retained-missing-checkout.txt"; rebind_files ;;
      lane-relative-checkout) printf 'relative/checkout\n' > "$case_dir/lane/checkout.txt"; rebind_files ;;
    esac
    if [ -n "$lane_edit" ]; then
        case $lane_edit in '{ print }'*) ;; *) lane_edit="$lane_edit { print }" ;; esac
        awk -F '\t' -v OFS='\t' "$lane_edit" "$case_dir/lane/$lane_file" > "$work/lane-edit"
        mv "$work/lane-edit" "$case_dir/lane/$lane_file"
        rebind_files
    fi
    if [ -n "$filter" ]; then
        m=$case_dir/roles/bootstrap-converged/manifest.json
        cica_jq -S "$filter" "$m" > "$work/changed.json"
        mv "$work/changed.json" "$m"
        rebind
    fi
    digest=$(cica_sha "$case_dir/bundle.json")
    [ "$name" != untrusted-root ] || digest=$(cica_sha "$source/target/lanes/linux-1-a2-base/complete/bundle.json")
    attempt=2
    [ "$name" != lane-rerun-not-copied ] || fixture_attempt=3
    if fixture_cli verify "$source" "$case_dir" linux "$digest" "$work/jobs-$name.json" "$work/artifacts-$name.json" "$verify_lane" "$attempt" > "$work/$name.stdout" 2> "$work/$name.stderr"; then
        cica_fail "accepted negative fixture: $name"
    fi
    case $name in
      missing-route | wrong-route-*) grep -q 'fixpoint/parity proof incomplete' "$work/$name.stderr" ;;
    esac
    fixture_attempt=2
    record_result "$name" rejected
done
for unsafe in ../outside /outside 'C:/outside' 'a\..\outside'; do
    if cica_rel "$unsafe"; then cica_fail 'accepted unsafe path'; fi
    record_result "unsafe-path-$unsafe" rejected
done
if GITHUB_ACTIONS=true cica_context local > "$work/local-in-CI.stdout" 2> "$work/local-in-CI.stderr"; then cica_fail 'local fallback accepted in CI'; fi
record_result local-mode-forbidden-in-CI rejected
for lane in '' windows-1 linux-0 linux-1x; do
    if GITHUB_ACTIONS=true GITHUB_EVENT_NAME=pull_request GITHUB_SHA=$commit GITHUB_WORKFLOW_SHA=$commit \
      GITHUB_RUN_ID=1234 GITHUB_RUN_ATTEMPT=2 GITHUB_REPOSITORY=owner/repo \
      GITHUB_WORKFLOW_REF=owner/repo/.github/workflows/ci.yml@refs/pull/1/merge GITHUB_EVENT_PATH=$work/event.json \
      TYPELISP_CI_LANE=$lane cica_context github > "$work/lane-context.stdout" 2> "$work/lane-context.stderr"; then
        cica_fail "accepted producer lane '$lane' on linux"
    fi
    record_result "producer-lane-${lane:-missing}" rejected
done
# A partial producer has no complete bundle and cannot be sealed.
mkdir -p "$source/target/partial/draft/roles/bootstrap-converged.publishing" "$source/target/partial/draft/lane"
cp "$source/target/lanes/linux-1-a2-base/complete/context.json" "$source/target/partial/draft/context.json"
cp "$source/target/lanes/linux-1-a2-base/complete/lane/plan.txt" "$source/target/lanes/linux-1-a2-base/complete/lane/requested.txt" "$source/target/partial/draft/lane/"
partial_inputs=$source_real/target/lanes/linux-1-a2-base-inputs
if fixture_lane=linux-1 fixture_cli seal "$source" "$source/target/partial" linux "$partial_inputs/results.tsv" "$partial_inputs/timing.tsv" > "$work/partial-seal.stdout" 2> "$work/partial-seal.stderr"; then cica_fail 'partial publication sealed'; fi
[ ! -e "$source/target/partial/complete" ] || cica_fail 'partial became complete'
record_result partial-seal rejected
# A lane whose ci-verify.sh result is not a pass for every planned gate
# cannot seal a receipt: bootstrap-fixpoint, the repeat gate every lane plans,
# fails here and the bundle stays unsealed.
mkdir -p "$source/target/failed-seal/draft/lane"
for f in context.json source-set.sha256 toolchain.json; do cp "$source/target/lanes/linux-2-a2-base/complete/$f" "$source/target/failed-seal/draft/"; done
cp "$source/target/lanes/linux-2-a2-base/complete/lane/plan.txt" "$source/target/lanes/linux-2-a2-base/complete/lane/requested.txt" "$source/target/failed-seal/draft/lane/"
failed_inputs=$source_real/target/failed-seal-inputs
mkdir -p "$failed_inputs"
awk -F '\t' -v OFS='\t' '$1 == "bootstrap-fixpoint" { $2 = "unfinished" } { print }' "$source_real/target/lanes/linux-2-a2-base-inputs/results.tsv" > "$failed_inputs/results.tsv"
if fixture_lane=linux-2 fixture_cli seal "$source" "$source/target/failed-seal" linux "$failed_inputs/results.tsv" - > "$work/failed-seal.stdout" 2> "$work/failed-seal.stderr"; then cica_fail 'failed lane sealed'; fi
record_result failed-gate-seal rejected

# The lane aggregate (scripts/ci-lane.sh aggregate), the proof of a host's
# required check, runs the copied production scripts in the fixture checkout.
fixture_aggregate() { fixture_env "$source/scripts/ci-lane.sh" aggregate "$@"; }
# aggregate_case NAME pass|rejected HOST JOBS ARTIFACTS LANE=BUNDLE-DIR@ATTEMPT...
# Each bundle is downloaded under its lane's envelope name for that attempt;
# its digest file line is the bundle's own digest unless DIGEST_OVERRIDE is set.
aggregate_case() {
    _ac_name=$1 _ac_expect=$2 _ac_host=$3 _ac_jobs=$4 _ac_arts=$5
    shift 5
    _ac_root=$source/target/aggregate/$_ac_name
    mkdir -p "$_ac_root/downloads"
    : > "$_ac_root/digests.tsv"
    for _ac_spec in "$@"; do
        _ac_lane=${_ac_spec%%=*} _ac_rest=${_ac_spec#*=}
        _ac_dir=${_ac_rest%@*} _ac_attempt=${_ac_rest##*@}
        if [ "$_ac_dir" != none ]; then
            cp -R "$_ac_dir" "$_ac_root/downloads/$(envelope "$_ac_lane" "$_ac_attempt")"
            printf '%s\t%s\n' "$_ac_lane" "$(cica_sha "$_ac_dir/bundle.json")" >> "$_ac_root/digests.tsv"
        fi
    done
    [ -z "${DIGEST_OVERRIDE:-}" ] || printf '%s\n' "$DIGEST_OVERRIDE" > "$_ac_root/digests.tsv"
    if fixture_aggregate "$_ac_host" "$_ac_root/downloads" "$_ac_jobs" "$_ac_arts" "$_ac_root/digests.tsv" "$_ac_root/out" \
        > "$_ac_root/stdout" 2> "$_ac_root/stderr"; then
        [ "$_ac_expect" = pass ] || cica_fail "aggregator accepted negative fixture: $_ac_name"
    else
        [ "$_ac_expect" = rejected ] || { sed 's/^/  /' "$_ac_root/stderr" >&2; cica_fail "aggregator rejected positive fixture: $_ac_name"; }
    fi
    record_result "aggregate-$_ac_name" "$_ac_expect"
}
L=$source/target/lanes
lj1="CI lane linux-1|2|success|$T0|$T10|runner-linux-1"
lj2="CI lane linux-2|2|success|$T0|$T10|runner-linux-2"
wj1="CI lane windows-1|2|success|$T0|$T10|runner-windows-1"
wj2="CI lane windows-2|2|success|$T0|$T10|runner-windows-2"
jobs_json "$work/agg.jobs.json" "$lj1" "$lj2" "$wj1" "$wj2"
artifacts_json "$work/agg.artifacts.json" "$(envelope linux-1 2)|$T5" "$(envelope linux-2 2)|$T5" "$(envelope windows-1 2)|$T5" "$(envelope windows-2 2)|$T5"
base_linux="linux-1=$L/linux-1-a2-base/complete@2 linux-2=$L/linux-2-a2-base/complete@2"
base_windows="windows-1=$L/windows-1-a2-base/complete@2 windows-2=$L/windows-2-a2-base/complete@2"
# shellcheck disable=SC2086
aggregate_case linux pass linux "$work/agg.jobs.json" "$work/agg.artifacts.json" $base_linux
out=$source/target/aggregate/linux/out
# The merged artifact keeps the ci-timing format: each gate's rows once, from
# its owning lane, and exactly one complete-verification row (slowest lane).
[ "$(grep -c '	complete-verification	' "$out/linux.tsv")" = 1 ] && [ "$(grep -c 'partial-verification' "$out/linux.tsv")" = 0 ] &&
    [ "$(grep -c '^bootstrap fixpoint	all	gate	' "$out/linux.tsv")" = 1 ] && [ "$(grep -c '	all	gate	' "$out/linux.tsv")" = 7 ] &&
    grep -q '^CI verification	all	complete-verification	5002	0	linux$' "$out/linux.tsv" || cica_fail 'merged timing differs from the contract'
cica_jq -e --arg root "$source_real" '.status=="pass" and .gates==7 and (.lanes|length)==2 and (.lanes|map(.attempt)|unique)==[2] and
  (.lanes[]|select(.lane=="linux-1")|.duplicates)==["bootstrap-compiler"] and (.seeds|length)==1 and
  (.lanes[]|select(.lane=="linux-2")|.duplicates)==["bootstrap-fixpoint"] and
  (.lanes|map(.bootstrap_parity.parity_mode))==["full","sibling"] and
  .checkout==$root and (.lanes|map(.checkout)|unique)==[$root]' "$out/coverage.json" > /dev/null || cica_fail 'coverage proof incomplete'
record_result aggregate-merged-timing-and-proof pass
# shellcheck disable=SC2086
aggregate_case windows pass windows "$work/agg.jobs.json" "$work/agg.artifacts.json" $base_windows
aggregate_case windows-stage4-producer-match pass windows "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "windows-1=$fallback@2" "windows-2=$L/windows-2-a2-base/complete@2"
for proof_host in linux windows; do
    for variant in missing-parity-timing missing-parity-artifact; do
        build_lane "$proof_host" "$proof_host-1" 2 "$variant"
        aggregate_case "$proof_host-$variant" rejected "$proof_host" "$work/agg.jobs.json" "$work/agg.artifacts.json" \
            "$proof_host-1=$L/$proof_host-1-a2-$variant/complete@2" "$proof_host-2=$L/$proof_host-2-a2-base/complete@2"
    done
    grep -q 'missing successful embedded parity receipt' "$source/target/aggregate/$proof_host-missing-parity-timing/stderr"
    grep -q 'fixpoint/parity proof incomplete' "$source/target/aggregate/$proof_host-missing-parity-artifact/stderr"
    for variant in stage2-producer-mismatch stage3-assembly-mismatch; do
        build_lane "$proof_host" "$proof_host-2" 2 "$variant"
        aggregate_case "$proof_host-$variant" rejected "$proof_host" "$work/agg.jobs.json" "$work/agg.artifacts.json" \
            "$proof_host-1=$L/$proof_host-1-a2-base/complete@2" "$proof_host-2=$L/$proof_host-2-a2-$variant/complete@2"
        grep -q 'stage2 producer or stage3.s differs' "$source/target/aggregate/$proof_host-$variant/stderr"
    done
done
# A lane aggregates in its own job after uploading its envelope, so a lane job
# still running in this run attempt binds; one of an earlier attempt never does.
jobs_json "$work/in-progress.jobs.json" "$lj1" "CI lane linux-2|2|in_progress|$T0||runner-linux-2"
# shellcheck disable=SC2086
aggregate_case lane-in-progress-this-attempt pass linux "$work/in-progress.jobs.json" "$work/agg.artifacts.json" $base_linux
fixture_attempt=3
# shellcheck disable=SC2086
aggregate_case lane-in-progress-earlier-attempt rejected linux "$work/in-progress.jobs.json" "$work/agg.artifacts.json" $base_linux
fixture_attempt=2
grep -q 'CI lane linux-2 did not succeed in attempt 2: in_progress' "$source/target/aggregate/lane-in-progress-earlier-attempt/stderr" ||
    cica_fail 'a lane still running from an earlier attempt was not the rejection reason'
# finish lists the run through a stub API: it leaves the check to a lane still
# running without its envelope, and otherwise fetches each executed-attempt
# envelope by id and requires the archive digest recorded at upload.
finish_bin=$work/finish-bin finish_api=$work/finish-api
mkdir -p "$finish_bin" "$finish_api/zips"
cat > "$finish_bin/gh" <<'EOF'
#!/usr/bin/env sh
for endpoint in "$@"; do :; done
case "$endpoint" in
    */jobs\?*) cat "$FINISH_API/jobs.json" ;;
    */artifacts\?*) cat "$FINISH_API/artifacts.json" ;;
    */zip) id=${endpoint%/zip}; cat "$FINISH_API/zips/${id##*/}" ;;
    *) exit 1 ;;
esac
EOF
printf '#!/usr/bin/env sh\nwhile [ "$#" -gt 3 ]; do shift; done\ncp -R "$(cat "$1")/." "$3/"\n' > "$finish_bin/unzip"
printf '#!/usr/bin/env sh\n' > "$finish_bin/sleep"
chmod +x "$finish_bin/gh" "$finish_bin/unzip" "$finish_bin/sleep"
cica_jq '[.]' "$work/in-progress.jobs.json" > "$finish_api/jobs.json"
printf '%s\n' "$L/linux-1-a2-base/complete" > "$finish_api/zips/11"
printf '%s\n' "$L/linux-2-a2-base/complete" > "$finish_api/zips/12"
# finish_case NAME ready=0|ready=1|rejected JQ LANE:ID...: list the envelopes, edited by JQ.
finish_case() {
    _fc_name=$1 _fc_expect=$2 _fc_edit=$3
    shift 3
    for _fc in "$@"; do
        printf '%s|%s|sha256:%s\n' "$(envelope "${_fc%:*}" 2)" "${_fc#*:}" "$(cica_sha "$finish_api/zips/${_fc#*:}")"
    done | cica_jq -RsS --arg h "$commit" --arg t "$T5" '[{artifacts: split("\n")|map(select(length>0)|split("|")|
        {name:.[0],id:(.[1]|tonumber),digest:.[2],expired:false,created_at:$t,workflow_run:{id:1234,head_sha:$h}})}]|'"$_fc_edit" > "$finish_api/artifacts.json"
    _fc_rc=0
    fixture_env env PATH="$finish_bin:$PATH" FINISH_API="$finish_api" "$source/scripts/ci-lane.sh" finish linux "$work/finish-$_fc_name" \
        > "$work/finish-$_fc_name.out" 2> "$work/finish-$_fc_name.err" || _fc_rc=$?
    case "$_fc_expect:$_fc_rc" in
        rejected:0) cica_fail "finish accepted negative fixture: $_fc_name" ;;
        rejected:*) record_result "finish-$_fc_name" rejected ;;
        *:0) [ "$(cat "$work/finish-$_fc_name.out")" = "$_fc_expect" ] || cica_fail "finish $_fc_name did not print $_fc_expect"
            record_result "finish-$_fc_name" pass ;;
        *) sed 's/^/  /' "$work/finish-$_fc_name.err" >&2; cica_fail "finish rejected positive fixture: $_fc_name" ;;
    esac
}
finish_case sibling-running ready=0 . linux-1:11
finish_case last-lane ready=1 . linux-1:11 linux-2:12
cica_jq -e '.status=="pass" and (.lanes|length)==2' "$work/finish-last-lane/proof/coverage.json" > /dev/null || cica_fail 'finish wrote no coverage proof'
finish_case substituted-archive rejected '.[0].artifacts[1].digest="sha256:"+("0"*64)' linux-1:11 linux-2:12
grep -q 'differs from the archive its lane uploaded' "$work/finish-substituted-archive.err" || cica_fail 'a substituted archive was not the rejection reason'
for conclusion in failure cancelled skipped; do
    jobs_json "$work/lane-$conclusion.jobs.json" "CI lane linux-1|2|$conclusion|$T0|$T10|runner-linux-1" "$lj2"
    # shellcheck disable=SC2086
    aggregate_case "lane-$conclusion" rejected linux "$work/lane-$conclusion.jobs.json" "$work/agg.artifacts.json" $base_linux
done
jobs_json "$work/omitted-lane.jobs.json" "$lj1"
# shellcheck disable=SC2086
aggregate_case omitted-lane-job rejected linux "$work/omitted-lane.jobs.json" "$work/agg.artifacts.json" $base_linux
aggregate_case omitted-lane-envelope rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" "linux-1=$L/linux-1-a2-base/complete@2"
jobs_json "$work/duplicate-lane.jobs.json" "$lj1" "$lj1" "$lj2"
# shellcheck disable=SC2086
aggregate_case duplicate-lane-job rejected linux "$work/duplicate-lane.jobs.json" "$work/agg.artifacts.json" $base_linux
for variant in missing-gate missing-oracle extra-gate; do
    build_lane linux linux-2 2 "$variant"
    aggregate_case "receipt-$variant" rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
        "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-a2-$variant/complete@2"
done
# Wrong host, lane or head; corrupt and partial envelopes; a substituted digest.
aggregate_case wrong-host rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/windows-1-a2-base/complete@2"
aggregate_case swapped-lanes rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-2-a2-base/complete@2" "linux-2=$L/linux-1-a2-base/complete@2"
cica_jq -nS --arg h "$commit" '{repository:{full_name:"owner/repo"},pull_request:{head:{sha:("f"*40)}}}' > "$work/event-other-head.json"
cp "$work/event.json" "$work/event-tested-head.json"
cp "$work/event-other-head.json" "$work/event.json"
# shellcheck disable=SC2086
aggregate_case wrong-head rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" $base_linux
cp "$work/event-tested-head.json" "$work/event.json"
cp -R "$L/linux-2-a2-base/complete" "$L/linux-2-corrupt"
printf corrupt >> "$L/linux-2-corrupt/roles/bootstrap-converged/payload/compiler"
aggregate_case corrupt-envelope rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-corrupt@2"
cp -R "$L/linux-2-a2-base/complete" "$L/linux-2-partial"
mv "$L/linux-2-partial/lane/timing.tsv" "$work/retained-partial-timing.tsv"
aggregate_case partial-envelope rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-partial@2"
DIGEST_OVERRIDE="linux-1	$(cica_sha "$L/linux-1-a2-base/complete/bundle.json")
linux-2	$(cica_sha "$L/linux-1-a2-base/complete/bundle.json")"
# shellcheck disable=SC2086
aggregate_case substituted-digest rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" $base_linux
DIGEST_OVERRIDE=
# One converged compiler: a seed race (another stage0 seed) is allowed only
# with an equal compiler; a different compiler is a determinism defect.
build_lane linux linux-2 2 other-seed
aggregate_case seed-race-equal-compiler pass linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-a2-other-seed/complete@2"
cica_jq -e '(.seeds|length)==2' "$source/target/aggregate/seed-race-equal-compiler/out/coverage.json" > /dev/null || cica_fail 'seed race not recorded'
build_lane linux linux-2 2 other-payload
aggregate_case stage2-mismatch rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-a2-other-payload/complete@2"
build_lane linux linux-2 2 other-seed-payload
aggregate_case seed-race-other-compiler rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-a2-other-seed-payload/complete@2"
# Windows compares raw payload bytes like Linux (the bootstrap links with a
# fixed TimeDateStamp): a different link time, or one changed COFF header
# byte on either side of it, is a different compiler.
for variant in other-payload timestamp coff-before coff-after; do
    build_lane windows windows-2 2 "$variant"
    aggregate_case "windows-stage2-$variant" rejected windows "$work/agg.jobs.json" "$work/agg.artifacts.json" \
        "windows-1=$L/windows-1-a2-base/complete@2" "windows-2=$L/windows-2-a2-$variant/complete@2"
done
# A compiler difference between lanes that ran different native toolchains
# still fails, diagnosed as runner image skew.
build_lane linux linux-2 2 other-toolchain-payload
aggregate_case toolchain-skew rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-a2-other-toolchain-payload/complete@2"
grep -q 'ran different native toolchains' "$source/target/aggregate/toolchain-skew/stderr" ||
    cica_fail 'toolchain skew was not diagnosed'
# A lane may consume the bootstrap set its sibling sealed as exported, either
# way round, when it reproduced stage3 (the matched stage3.s) and recorded a
# passing transported proof. Every other transport receipt fails.
build_lane linux linux-1 2 exported
build_lane linux linux-2 2 transported
aggregate_case transported pass linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-exported/complete@2" "linux-2=$L/linux-2-a2-transported/complete@2"
grep -q "linux-2 consumed linux-1's bootstrap set $transport_set" "$source/target/aggregate/transported/stdout" &&
    cica_jq -e --arg s "$transport_set" '(.lanes|map(.transport))==[{role:"exported",sibling:"linux-2",set_sha256:$s},{role:"transported",sibling:"linux-1",set_sha256:$s}] and
      (.lanes|map(.bootstrap_parity.parity_mode))==["full","sibling"]' "$source/target/aggregate/transported/out/coverage.json" > /dev/null ||
    cica_fail 'transported bootstrap not recorded in the coverage proof'
build_lane windows windows-1 2 transported
build_lane windows windows-2 2 exported
aggregate_case transported-first-lane pass windows "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "windows-1=$L/windows-1-a2-transported/complete@2" "windows-2=$L/windows-2-a2-exported/complete@2"
for variant in transported-tampered transported-stage3-mismatch transported-missing-proof; do
    build_lane linux linux-2 2 "$variant"
    aggregate_case "$variant" rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
        "linux-1=$L/linux-1-a2-exported/complete@2" "linux-2=$L/linux-2-a2-$variant/complete@2"
done
grep -q 'consumed a bootstrap set its sibling did not seal as exported' "$source/target/aggregate/transported-tampered/stderr" &&
    grep -q 'stage2 producer or stage3.s differs' "$source/target/aggregate/transported-stage3-mismatch/stderr" &&
    grep -q 'missing successful transported bootstrap proof receipt for linux-2' "$source/target/aggregate/transported-missing-proof/stderr" ||
    cica_fail 'transported bootstrap rejection reason changed'
aggregate_case transported-without-export rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-a2-transported/complete@2"
grep -q 'consumed a bootstrap set its sibling did not seal as exported' "$source/target/aggregate/transported-without-export/stderr" ||
    cica_fail 'a set nobody exported was not the rejection reason'
build_lane linux linux-1 2 transported
aggregate_case transported-both rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-transported/complete@2" "linux-2=$L/linux-2-a2-transported/complete@2"
grep -q 'both linux lanes consumed a transported bootstrap' "$source/target/aggregate/transported-both/stderr" ||
    cica_fail 'two consuming lanes were not the rejection reason'
case_dir=$L/linux-2-malformed-transport
cp -R "$L/linux-2-a2-transported/complete" "$case_dir"
printf 'transported\tlinux-2\t%s\n' "$transport_set" > "$case_dir/lane/transport.tsv"
rebind_files
aggregate_case transported-from-itself rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-exported/complete@2" "linux-2=$case_dir@2"
grep -q 'malformed bootstrap transport receipt' "$source/target/aggregate/transported-from-itself/stderr" ||
    cica_fail 'a malformed transport receipt was not rejected at readback'
# The converged compiler embeds the checkout path, so a host's lanes must
# record one path; a lane that recorded another fails, unmasked.
case_dir=$L/linux-2-other-checkout
cp -R "$L/linux-2-a2-base/complete" "$case_dir"
printf '/other/checkout\n' > "$case_dir/lane/checkout.txt"
rebind_files
aggregate_case checkout-path-differs rejected linux "$work/agg.jobs.json" "$work/agg.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$case_dir@2"
grep -q 'checkout paths differ between linux lanes' "$source/target/aggregate/checkout-path-differs/stderr" ||
    cica_fail 'checkout path mismatch was not the rejection reason'
# "Re-run failed jobs": linux-1 ran in attempt 1 and was copied into attempt
# 2; linux-2 failed in attempt 1 and re-ran. Each binds to its executed
# attempt. A lane that really re-ran leaves its older envelope stale.
build_lane linux linux-1 1 base
jobs_json "$work/rerun.jobs.json" "CI lane linux-1|1|success|$T0|$T10|runner-linux-1" "CI lane linux-2|1|failure|$T0|$T10|runner-linux-2" \
    "CI lane linux-1|2|success|$T0|$T10|runner-linux-1" "CI lane linux-2|2|success|$T20|$T30|runner-linux-2b"
artifacts_json "$work/rerun.artifacts.json" "$(envelope linux-1 1)|$T5" "$(envelope linux-2 2)|$T25"
aggregate_case partial-rerun-bound-to-executed-attempts pass linux "$work/rerun.jobs.json" "$work/rerun.artifacts.json" \
    "linux-1=$L/linux-1-a1-base/complete@1" "linux-2=$L/linux-2-a2-base/complete@2"
aggregate_case partial-rerun-without-executed-envelope rejected linux "$work/rerun.jobs.json" "$work/rerun.artifacts.json" \
    "linux-1=$L/linux-1-a2-base/complete@2" "linux-2=$L/linux-2-a2-base/complete@2"
jobs_json "$work/stale.jobs.json" "CI lane linux-1|1|success|$T0|$T10|runner-linux-1" "CI lane linux-1|2|success|$T20|$T30|runner-linux-1b" \
    "CI lane linux-2|2|success|$T20|$T30|runner-linux-2"
artifacts_json "$work/stale.artifacts.json" "$(envelope linux-1 1)|$T5" "$(envelope linux-1 2)|$T25" "$(envelope linux-2 2)|$T25"
# linux-1 consumed linux-2's attempt-1 set; linux-2 then failed (its envelope
# with that export never sealed) and re-ran in attempt 2. The consumed set is
# bound when the re-run exported the same set contents, or else to the set
# linux-2 exported in attempt 1 (its stage1 differs when the stage0 seed moved
# between the attempts): that artifact alone is fetched, unpacked with the
# consumer's checks and must hold the consumed digest and the host's stage3.s
# and converged compiler. Without such an export the set is bound to nothing.
# The sets here are real slim sets of the lanes' stage3.s and compiler payload,
# served by a stub artifact API by id.
agg_sets=$work/agg-sets
(
    . "$ROOT/scripts/lib-ci-local.sh"
    . "$ROOT/scripts/lib-ci-bootstrap-transport.sh"
    mkdir -p "$agg_sets/root/target/build-stage0" "$agg_sets/root/target/embedded-stdlib-tlci"
    printf %s "$commit" > "$agg_sets/root/target/build-stage0/git-hash.txt"
    printf %s "$tree" > "$agg_sets/root/target/build-stage0/tree-hash.txt"
    printf 'image\n' > "$agg_sets/root/target/embedded-stdlib-tlci/stdlib.tlci"
    printf 'tlch\n' > "$agg_sets/root/target/embedded-stdlib-tlci/stdlib.tlci.tlch"
    # agg_set NAME STAGE1 STAGE3.S STAGE3: pack a set into $agg_sets/NAME.
    agg_set() {
        w=$agg_sets/$1-workdir
        mkdir -p "$w/lib" "$w/stage2-object" "$w/stage3-object" "$w/stage2-embedded-stdlib"
        printf 'image\n' > "$w/stage2-embedded-stdlib/stdlib.tlci"
        printf 'tlch\n' > "$w/stage2-embedded-stdlib/stdlib.tlci.tlch"
        printf 'receipt\n' > "$w/stage2-embedded-stdlib/receipt"
        printf '#!/bin/sh\n# %s\n' "$2" > "$w/stage1"
        cp "$4" "$w/stage2"; cp "$4" "$w/stage3"; chmod +x "$w/stage1" "$w/stage2" "$w/stage3"
        cp "$3" "$w/stage2.s"; cp "$3" "$w/stage3.s"
        printf 'object\n' > "$w/stage2-object/compiler.o"
        printf 'object\n' > "$w/stage3-object/compiler.o"
        printf 'embedded-strict\n' > "$w/stage3-route"
        printf 'archive\n' > "$w/lib/libstd.a"
        ci_bootstrap_transport_pack "$agg_sets/root" "$w" "$w/stage3" "$agg_sets/$1" > /dev/null
    }
    conv=$source_real/target/lanes/linux-2-a2-base-inputs/compiler
    printf 'other assembly\n' > "$agg_sets/other.s"
    cp "$conv" "$agg_sets/other-compiler"
    printf X | dd of="$agg_sets/other-compiler" bs=1 seek=100 conv=notrunc 2>/dev/null
    agg_set seed-a "seed a" "$source/target/bootstrap-fixpoint/stage3.s" "$conv"
    agg_set other-stage3 "seed a" "$agg_sets/other.s" "$conv"
    agg_set other-converged "seed a" "$source/target/bootstrap-fixpoint/stage3.s" "$agg_sets/other-compiler"
    mkdir -p "$agg_sets/tampered"
    cp "$agg_sets/seed-a/bootstrap-set.tar" "$agg_sets/tampered/"
    cp "$agg_sets/other-stage3/bootstrap-set.sha256" "$agg_sets/tampered/"
) || cica_fail 'could not pack the aggregate bootstrap sets'
agg_bin=$work/agg-bin
mkdir -p "$agg_bin"
cat > "$agg_bin/gh" <<'EOF'
#!/usr/bin/env sh
set -eu
case "$2" in
    */actions/artifacts/*/zip) id=${2%/zip}; id=${id##*/}; [ -f "$AGG_SET_IDS/$id" ] || exit 1; cat "$AGG_SET_IDS/$id" ;;
    *) exit 1 ;;
esac
EOF
cat > "$agg_bin/unzip" <<'EOF'
#!/usr/bin/env sh
set -eu
zip= dest=
while [ "$#" -gt 0 ]; do
    case "$1" in -d) dest=$2; shift 2 ;; -*) shift ;; *) zip=$1; shift ;; esac
done
set_dir=$(cat "$zip")
cp "$set_dir/bootstrap-set.tar" "$set_dir/bootstrap-set.sha256" "$dest/"
EOF
chmod +x "$agg_bin/gh" "$agg_bin/unzip"
mkdir -p "$agg_sets/ids"
for agg_id in 1:seed-a 2:other-stage3 3:other-converged 4:tampered; do
    printf '%s\n' "$agg_sets/${agg_id#*:}" > "$agg_sets/ids/${agg_id%%:*}"
done
seed_a_set=$(cat "$agg_sets/seed-a/bootstrap-set.sha256")
other_stage3_set=$(cat "$agg_sets/other-stage3/bootstrap-set.sha256")
other_converged_set=$(cat "$agg_sets/other-converged/bootstrap-set.sha256")
fixture_transport_set=$transport_set
transport_set=$seed_a_set
build_lane linux linux-1 1 transported
build_lane linux linux-2 2 exported
transport_set=$fixture_transport_set
build_lane linux linux-2 2 exported-rebuilt
# rerun_artifacts OUT [ID [CREATED]]: the re-run listing plus linux-2's attempt-1
# set as artifact ID, created at CREATED (default inside its attempt-1 job).
rerun_artifacts() {
    if [ -n "${2:-}" ]; then
        artifacts_json "$1" "$(envelope linux-1 1)|$T5" "$(envelope linux-2 2)|$T25" "ci-bootstrap-linux-2-r1234-a1|${3:-$T5}|$2"
    else
        artifacts_json "$1" "$(envelope linux-1 1)|$T5" "$(envelope linux-2 2)|$T25"
    fi
}
# rerun_case NAME pass|rejected ARTIFACTS CONSUMER-BUNDLE [JOBS]
rerun_case() {
    _rc_saved_path=$PATH
    PATH="$agg_bin:$PATH" AGG_SET_IDS="$agg_sets/ids"; export PATH AGG_SET_IDS
    aggregate_case "failed-producer-rerun-$1" "$2" linux "${5:-$work/rerun.jobs.json}" "$3" \
        "linux-1=$4@1" "linux-2=$L/linux-2-a2-exported-rebuilt/complete@2"
    PATH=$_rc_saved_path; export PATH
}
rerun_artifacts "$work/rerun-export.artifacts.json" 1
rerun_artifacts "$work/rerun-no-attempt-export.artifacts.json"
rerun_artifacts "$work/rerun-other-stage3.artifacts.json" 2
rerun_artifacts "$work/rerun-other-converged.artifacts.json" 3
rerun_artifacts "$work/rerun-tampered.artifacts.json" 4
rerun_artifacts "$work/rerun-late-export.artifacts.json" 1 "$T25"
for agg_variant in 'other-run:.workflow_run.id = 4321' 'other-head:.workflow_run.head_sha = ("f" * 40)' 'expired:.expired = true'; do
    cica_jq -S "(.artifacts[] | select(.name == \"ci-bootstrap-linux-2-r1234-a1\")) |= (${agg_variant#*:})" \
        "$work/rerun-export.artifacts.json" > "$work/rerun-${agg_variant%%:*}-export.artifacts.json" ||
        cica_fail "could not write the ${agg_variant%%:*} attempt-export listing"
done
aggregate_case failed-producer-rerun-same-set pass linux "$work/rerun.jobs.json" "$work/rerun.artifacts.json" \
    "linux-1=$L/linux-1-a1-transported/complete@1" "linux-2=$L/linux-2-a2-exported/complete@2"
rerun_case bound-to-consumer-attempt-export pass "$work/rerun-export.artifacts.json" "$L/linux-1-a1-transported/complete"
grep -q "consumed set $seed_a_set is linux-2's attempt-1 export ci-bootstrap-linux-2-r1234-a1" \
    "$source/target/aggregate/failed-producer-rerun-bound-to-consumer-attempt-export/stdout" &&
    cica_jq -e '(.lanes|map(.transport.bound_export))==[{attempt:1,artifact:"ci-bootstrap-linux-2-r1234-a1"},null]' \
        "$source/target/aggregate/failed-producer-rerun-bound-to-consumer-attempt-export/out/coverage.json" > /dev/null ||
    cica_fail 'attempt-export binding not reported or not recorded in the coverage proof'
# Rejected: no attempt-1 export; one holding another set (digest matching
# neither the attempt-1 nor the latest export); a planted set whose recorded
# digest is not its contents; sets sealing another stage3.s or converged
# compiler (consumed digests rebound to them); an export created outside
# linux-2's attempt-1 job, in another workflow run, for another head commit, or
# expired; linux-2 not executed in attempt 1.
rerun_case no-attempt-export rejected "$work/rerun-no-attempt-export.artifacts.json" "$L/linux-1-a1-transported/complete"
rerun_case neither-export rejected "$work/rerun-other-stage3.artifacts.json" "$L/linux-1-a1-transported/complete"
rerun_case tampered-attempt-export rejected "$work/rerun-tampered.artifacts.json" "$L/linux-1-a1-transported/complete"
rerun_case late-attempt-export rejected "$work/rerun-late-export.artifacts.json" "$L/linux-1-a1-transported/complete"
for agg_variant in other-run other-head expired; do
    rerun_case "$agg_variant-attempt-export" rejected "$work/rerun-$agg_variant-export.artifacts.json" "$L/linux-1-a1-transported/complete"
done
for agg_variant in other-stage3:"$other_stage3_set" other-converged:"$other_converged_set"; do
    case_dir=$L/linux-1-a1-transported-${agg_variant%%:*}
    rm -rf "$case_dir"
    cp -R "$L/linux-1-a1-transported/complete" "$case_dir"
    printf 'transported\tlinux-2\t%s\n' "${agg_variant#*:}" > "$case_dir/lane/transport.tsv"
    rebind_files
done
rerun_case attempt-export-other-stage3 rejected "$work/rerun-other-stage3.artifacts.json" "$L/linux-1-a1-transported-other-stage3"
rerun_case attempt-export-other-converged rejected "$work/rerun-other-converged.artifacts.json" "$L/linux-1-a1-transported-other-converged"
jobs_json "$work/rerun-not-executed.jobs.json" "CI lane linux-1|1|success|$T0|$T10|runner-linux-1" \
    "CI lane linux-1|2|success|$T0|$T10|runner-linux-1" "CI lane linux-2|2|success|$T20|$T30|runner-linux-2b"
rerun_case sibling-not-in-attempt rejected "$work/rerun-export.artifacts.json" "$L/linux-1-a1-transported/complete" "$work/rerun-not-executed.jobs.json"
aggregate_case failed-producer-rerun-no-export rejected linux "$work/rerun.jobs.json" "$work/rerun.artifacts.json" \
    "linux-1=$L/linux-1-a1-transported/complete@1" "linux-2=$L/linux-2-a2-base/complete@2"
for _fpr in no-attempt-export:'sealed no bootstrap set export' neither-export:'not the consumed' \
    tampered-attempt-export:'fails the bootstrap set checks' late-attempt-export:'sealed no bootstrap set export' \
    other-run-attempt-export:'sealed no bootstrap set export' other-head-attempt-export:'sealed no bootstrap set export' \
    expired-attempt-export:'sealed no bootstrap set export' \
    attempt-export-other-stage3:'other than the host' attempt-export-other-converged:'other than the host' \
    sibling-not-in-attempt:'sealed no bootstrap set export' no-export:'sealed no bootstrap set export'; do
    _fpr_dir=$source/target/aggregate/failed-producer-rerun-${_fpr%%:*}
    grep -q "${_fpr#*:}" "$_fpr_dir/stderr" &&
        grep -q 'consumed a bootstrap set its sibling did not seal as exported' "$_fpr_dir/stderr" ||
        cica_fail "failed-producer re-run (${_fpr%%:*}) was not rejected for the unbound set"
done
aggregate_case stale-attempt-envelope rejected linux "$work/stale.jobs.json" "$work/stale.artifacts.json" \
    "linux-1=$L/linux-1-a1-base/complete@1" "linux-2=$L/linux-2-a2-base/complete@2"
aggregate_case stale-envelope-renamed rejected linux "$work/stale.jobs.json" "$work/stale.artifacts.json" \
    "linux-1=$L/linux-1-a1-base/complete@2" "linux-2=$L/linux-2-a2-base/complete@2"
# The assignment itself fails closed: unassigned, doubly assigned, unknown,
# undeclared duplicate, stale declaration, a third lane, a gate on a host it
# does not run on. Each variant is checked, then scripts/ci-gates.d is restored.
lane_restore_gates() {
    git -C "$source" checkout -q -- scripts/ci-gates.d
    git -C "$source" clean -qf -- scripts/ci-gates.d
}
lane_check_case() {
    _lc_name=$1 _lc_gate=$2 _lc_awk=$3
    awk -F '\t' -v OFS='\t' "$_lc_awk" "$source/scripts/ci-gates.d/$_lc_gate.tsv" > "$work/ci-gate.variant"
    cp "$work/ci-gate.variant" "$source/scripts/ci-gates.d/$_lc_gate.tsv"
    if "$source/scripts/ci-lane.sh" check > "$work/check-$_lc_name.stdout" 2> "$work/check-$_lc_name.stderr"; then
        lane_restore_gates
        cica_fail "accepted lane assignment variant: $_lc_name"
    fi
    lane_restore_gates
    record_result "assignment-$_lc_name" rejected
}
"$source/scripts/ci-lane.sh" check > "$work/check-base.stdout"
record_result assignment-base pass
lane_check_case unassigned-gate fixture-gate-c '$1 == "fixture-gate-c" { $10 = "-" } { print }'
lane_check_case doubly-assigned fixture-gate-c '{ print } $1 == "fixture-gate-c" { print }'
lane_check_case unknown-gate fixture-gate-c '$1 == "fixture-gate-c" { $5 = $5 ",fixture-unknown-gate" } { print }'
lane_check_case undeclared-duplicate bootstrap-fixpoint '$1 == "bootstrap-fixpoint" { $10 = "linux-2" } { print }'
lane_check_case stale-duplicate-declaration fixture-self-test '$1 == "fixture-self-test" { $10 = "linux-2+linux-1" } { print }'
lane_check_case moved-need-undeclared fixture-gate-c '$1 == "fixture-gate-c" { $10 = "linux-1" } { print }'
lane_check_case third-lane fixture-self-test '$1 == "fixture-self-test" { $10 = "linux-3" } { print }'
lane_check_case wrong-host-lane fixture-gate-b '$1 == "fixture-gate-b" { $10 = "windows-1" } { print }'
lane_check_case gate-not-on-host stage2-opt1-opt2-build-invariance '$1 == "stage2-opt1-opt2-build-invariance" { $11 = "windows-2" } { print }'
# setup: four build-invariance workers on the lane that plans the gate.
# Each setup must succeed, so an empty worker count is never a failed setup.
fixture_setup() {
    "$source/scripts/ci-lane.sh" setup "$1" > "$work/lane-setup-$1.txt" || {
        lane_restore_gates
        cica_fail "lane setup failed: $1"
    }
}
setup_field() { sed -n "s/^$2=//p" "$work/lane-setup-$1.txt"; }
fixture_setup linux-1
fixture_setup linux-2
[ "$(setup_field linux-1 build_invariance_workers)" = 4 ] && [ -z "$(setup_field linux-2 build_invariance_workers)" ] &&
    [ "$(setup_field linux-1 gates)" = bootstrap-fixpoint,fixture-opt2-cli,stage2-opt1-opt2-build-invariance ] || cica_fail 'lane setup changed'
record_result setup-four-workers-when-isolated pass
# fixture-self-test can run beside build-invariance in linux-1.
awk -F '\t' -v OFS='\t' '$1 == "fixture-self-test" { $10 = "linux-1" } { print }' \
    "$source/scripts/ci-gates.d/fixture-self-test.tsv" > "$work/ci-gate.shared-self-test"
cp "$work/ci-gate.shared-self-test" "$source/scripts/ci-gates.d/fixture-self-test.tsv"
fixture_setup linux-1
case ",$(setup_field linux-1 gates)," in
    *,fixture-self-test,*) ;;
    *) lane_restore_gates; cica_fail 'shared leaf is not planned in linux-1' ;;
esac
shared_workers=$(setup_field linux-1 build_invariance_workers)
# Reserving the lane's whole ci-verify budget keeps the leaf from starting
# beside build-invariance again.
awk -F '\t' -v OFS='\t' '$1 == "stage2-opt1-opt2-build-invariance" { $7 = 14336 } { print }' \
    "$source/scripts/ci-gates.d/stage2-opt1-opt2-build-invariance.tsv" > "$work/ci-gate.exclusive-invariance"
cp "$work/ci-gate.exclusive-invariance" "$source/scripts/ci-gates.d/stage2-opt1-opt2-build-invariance.tsv"
fixture_setup linux-1
exclusive_workers=$(setup_field linux-1 build_invariance_workers)
lane_restore_gates
[ "$shared_workers" = 4 ] || cica_fail 'shared build-invariance reservation did not grant four workers'
record_result setup-four-workers-beside-shared-leaf pass
[ "$exclusive_workers" = 4 ] || cica_fail 'exclusive build-invariance reservation did not grant four workers'
record_result setup-four-workers-when-exclusive pass
# fetch-api retries transient HTTP failures, stops on a non-retryable one, and
# never publishes a partial response. A fake gh replaces the CLI in PATH; the
# production fetch-api path, filter and atomic publication still run.
fetch_api_bin=$work/fetch-api-bin
mkdir "$fetch_api_bin"
cat > "$fetch_api_bin/gh" <<'EOF'
#!/usr/bin/env sh
set -eu
count=$(cat "$FETCH_API_COUNT" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$FETCH_API_COUNT"
if [ "$count" -le "$FETCH_API_FAIL_ATTEMPTS" ]; then
    case "$FETCH_API_FAIL_STATUS" in
        502) printf 'gh: Bad Gateway (HTTP 502)\n' >&2 ;;
        503) printf 'gh: Service Unavailable (HTTP 503)\n' >&2 ;;
        404) printf 'gh: Not Found (HTTP 404)\n' >&2 ;;
        *) printf 'gh: failure (HTTP %s)\n' "$FETCH_API_FAIL_STATUS" >&2 ;;
    esac
    [ -z "${FETCH_API_RETRY_AFTER:-}" ] || printf 'Retry-After: %s\n' "$FETCH_API_RETRY_AFTER" >&2
    exit 1
fi
cat "$FETCH_API_BODY"
EOF
chmod +x "$fetch_api_bin/gh"
cat > "$fetch_api_bin/sleep" <<'EOF'
#!/usr/bin/env sh
printf '%s\n' "$1" >> "$FETCH_API_SLEEP_LOG"
EOF
chmod +x "$fetch_api_bin/sleep"
fetch_api_case() {
    _fac_name=$1 _fac_expect=$2 _fac_attempts=$3 _fac_failures=$4 _fac_status=$5 _fac_count=$6 _fac_retry_after=${7:-}
    _fac_dir=$work/fetch-api-$_fac_name
    mkdir "$_fac_dir"
    printf '[{"jobs":[{"id":1}]},{"jobs":[{"id":2}]}]\n' > "$_fac_dir/body.json"
    printf '0\n' > "$_fac_dir/count"
    : > "$_fac_dir/sleeps"
    _fac_rc=0
    (PATH="$fetch_api_bin:$PATH"; export PATH
     FETCH_API_COUNT="$_fac_dir/count" FETCH_API_FAIL_ATTEMPTS="$_fac_failures" \
     FETCH_API_FAIL_STATUS="$_fac_status" FETCH_API_BODY="$_fac_dir/body.json" \
     FETCH_API_RETRY_AFTER="$_fac_retry_after" FETCH_API_SLEEP_LOG="$_fac_dir/sleeps" \
     CI_LANE_API_ATTEMPTS="$_fac_attempts" CI_LANE_API_RETRY_DELAYS=0 \
     CI_LANE_API_MAX_RETRY_AFTER="${_fac_retry_after:-0}" \
     "$source/scripts/ci-lane.sh" fetch-api "repos/owner/repo/actions/runs/1/jobs" \
         "$_fac_dir/jobs.json" '{jobs: [.[].jobs[]]}') > "$_fac_dir/stdout" 2> "$_fac_dir/stderr" || _fac_rc=$?
    [ "$(cat "$_fac_dir/count")" = "$_fac_count" ] ||
        cica_fail "fetch-api $_fac_name made the wrong number of attempts"
    if [ "$_fac_expect" = pass ]; then
        [ "$_fac_rc" = 0 ] || { sed 's/^/  /' "$_fac_dir/stderr" >&2; cica_fail "fetch-api $_fac_name failed"; }
        printf '{"jobs":[{"id":1},{"id":2}]}\n' > "$_fac_dir/expected.json"
        cica_jq -cS . "$_fac_dir/jobs.json" > "$_fac_dir/actual.canonical"
        cica_jq -cS . "$_fac_dir/expected.json" > "$_fac_dir/expected.canonical"
        cmp "$_fac_dir/actual.canonical" "$_fac_dir/expected.canonical" || cica_fail "fetch-api $_fac_name published the wrong body"
        if [ -n "$_fac_retry_after" ]; then
            grep -Fx "$_fac_retry_after" "$_fac_dir/sleeps" >/dev/null ||
                cica_fail "fetch-api $_fac_name did not honor Retry-After"
        fi
    else
        [ "$_fac_rc" -ne 0 ] || cica_fail "fetch-api $_fac_name accepted a failure"
        [ ! -e "$_fac_dir/jobs.json" ] || cica_fail "fetch-api $_fac_name left a partial output file"
    fi
    record_result "fetch-api-$_fac_name" "$_fac_expect"
}
fetch_api_case transient-502 pass 5 2 502 3
fetch_api_case transient-503 pass 5 1 503 2 7
fetch_api_case non-retryable-404 rejected 5 5 404 1
fetch_api_case exhausted rejected 3 3 502 3
# A lane's slim bootstrap set for its sibling (scripts/lib-ci-bootstrap-transport.sh):
# the consumer accepts only a slim stage3 fixpoint whose entry checks out, holds no
# file outside its SHA256SUMS, carries valid sealed-outputs.sha256 matching its
# carried stdlib.tlci, omits redundant/rebuilt outputs, has the producer's content
# digest, and whose stamps are this checkout's HEAD and tree. The digest ignores tar metadata.
(
    . "$ROOT/scripts/lib-ci-local.sh"
    . "$ROOT/scripts/lib-ci-bootstrap-transport.sh"
    t=$work/transport
    git clone -q "$source" "$t/root"
    mkdir -p "$t/root/target/build-stage0" "$t/root/target/embedded-stdlib-tlci" \
        "$t/workdir/lib" "$t/workdir/stage2-object" "$t/workdir/stage3-object" \
        "$t/workdir/stage2-embedded-stdlib"
    printf %s "$commit" > "$t/root/target/build-stage0/git-hash.txt"
    printf %s "$tree" > "$t/root/target/build-stage0/tree-hash.txt"
    printf 'image\n' > "$t/root/target/embedded-stdlib-tlci/stdlib.tlci"
    printf 'tlch\n' > "$t/root/target/embedded-stdlib-tlci/stdlib.tlci.tlch"
    printf 'surface\n' > "$t/root/target/embedded-stdlib-tlci/prelude-surface-linux.rodata"
    printf 'image\n' > "$t/workdir/stage2-embedded-stdlib/stdlib.tlci"
    printf 'tlch\n' > "$t/workdir/stage2-embedded-stdlib/stdlib.tlci.tlch"
    printf 'receipt\n' > "$t/workdir/stage2-embedded-stdlib/receipt"
    for f in stage1 stage2 stage3; do printf '#!/bin/sh\n# %s\n' "$f" > "$t/workdir/$f"; chmod +x "$t/workdir/$f"; done
    printf 'fixpoint\n' > "$t/workdir/stage2.s"
    printf 'fixpoint\n' > "$t/workdir/stage3.s"
    printf 'object\n' > "$t/workdir/stage2-object/compiler.o"
    printf 'object\n' > "$t/workdir/stage3-object/compiler.o"
    printf 'embedded-strict\n' > "$t/workdir/stage3-route"
    printf 'archive\n' > "$t/workdir/lib/libstd.a"
    unpack_case() {
        if ci_bootstrap_transport_unpack "$t/root" "$t/$1" "$t/$1-out" > "$t/$1.stdout" 2> "$t/$1.stderr"; then
            [ "$2" = pass ] || cica_fail "bootstrap set accepted: $1"
        else
            [ "$2" = rejected ] || { cat "$t/$1.stderr" >&2; cica_fail "bootstrap set rejected: $1"; }
            grep -q "$3" "$t/$1.stderr" || { cat "$t/$1.stderr" >&2; cica_fail "bootstrap set $1 rejected for another reason"; }
        fi
        record_result "bootstrap-transport-$1" "$2"
    }
    ci_bootstrap_transport_pack "$t/root" "$t/workdir" "$t/workdir/stage3" "$t/set" > "$t/pack.stdout"
    unpack_case set pass
    [ "$(cat "$t/set.stdout")" = "$(cat "$t/set/bootstrap-set.sha256")" ] &&
        [ -x "$t/set-out/set/bootstrap-fixpoint/stage1" ] &&
        [ -x "$t/set-out/set/bootstrap-fixpoint/stage2" ] &&
        [ -f "$t/set-out/set/bootstrap-fixpoint/stage3-route" ] &&
        [ -f "$t/set-out/set/bootstrap-fixpoint/stage2-embedded-stdlib/stdlib.tlci" ] &&
        [ -f "$t/set-out/set/embedded-stdlib-tlci/prelude-surface-linux.rodata" ] &&
        [ -f "$t/set-out/set/sealed-outputs.sha256" ] || cica_fail 'unpacked slim bootstrap set missing carried files'
    for omitted in bootstrap-fixpoint/stage2.s bootstrap-fixpoint/stage3.s \
        bootstrap-fixpoint/stage3 bootstrap-fixpoint/stage2-object bootstrap-fixpoint/stage3-object \
        embedded-stdlib-tlci/stdlib.tlci; do
        [ ! -e "$t/set-out/set/$omitted" ] || cica_fail "slim bootstrap set did not omit $omitted"
    done
    [ "$(ci_bootstrap_transport_sealed_digest "$t/set-out/set/sealed-outputs.sha256" bootstrap-fixpoint/stage3)" = "$(ci_bootstrap_transport_sha256 "$t/workdir/stage3")" ] &&
        [ "$(ci_bootstrap_transport_sealed_digest "$t/set-out/set/sealed-outputs.sha256" bootstrap-fixpoint/stage3-object/compiler.o)" = "$(ci_bootstrap_transport_sha256 "$t/workdir/stage3-object/compiler.o")" ] &&
        [ "$(ci_bootstrap_transport_sealed_digest "$t/set-out/set/sealed-outputs.sha256" bootstrap-fixpoint/stage3.s)" = "$(ci_bootstrap_transport_sha256 "$t/workdir/stage3.s")" ] &&
        [ "$(ci_bootstrap_transport_sealed_digest "$t/set-out/set/sealed-outputs.sha256" embedded-stdlib-tlci/stdlib.tlci)" = "$(ci_bootstrap_transport_sha256 "$t/root/target/embedded-stdlib-tlci/stdlib.tlci")" ] ||
        cica_fail 'sealed-outputs.sha256 digests do not match producer outputs'
    record_result bootstrap-transport-slim-omits-and-seals pass
    # Slim restore populates the workdir, sealed digests and both handoff path files.
    mkdir -p "$t/restored-root/target"
    ci_bootstrap_transport_restore "$t/set-out/set" "$t/restored-root" "$t/restored-root/target/bootstrap-fixpoint" \
        "$t/restored-s1.path" "$t/restored-s2.path" > "$t/restore.stdout"
    [ -f "$t/restored-root/target/bootstrap-fixpoint/transported-sealed-outputs.sha256" ] &&
        [ -f "$t/restored-root/target/embedded-stdlib-tlci/prelude-surface-linux.rodata" ] &&
        [ ! -e "$t/restored-root/target/embedded-stdlib-tlci/stdlib.tlci" ] &&
        [ "$(cat "$t/restored-s1.path")" = "$t/restored-root/target/bootstrap-fixpoint/stage1" ] &&
        [ "$(cat "$t/restored-s2.path")" = "$t/restored-root/target/bootstrap-fixpoint/stage3" ] ||
        cica_fail 'slim bootstrap restore produced unexpected layout'
    record_result bootstrap-transport-slim-restore pass
    # Windows slim set uses stage3.exe and stage3.obj.
    mkdir -p "$t/win-workdir/lib" "$t/win-workdir/stage2-embedded-stdlib"
    printf 'image\n' > "$t/win-workdir/stage2-embedded-stdlib/stdlib.tlci"
    for f in stage1.exe stage2.exe stage3.exe; do printf 'MZ %s\n' "$f" > "$t/win-workdir/$f"; done
    printf 'fixpoint\n' > "$t/win-workdir/stage2.s"
    printf 'fixpoint\n' > "$t/win-workdir/stage3.s"
    printf 'coff\n' > "$t/win-workdir/stage2.obj"
    printf 'coff\n' > "$t/win-workdir/stage3.obj"
    printf 'embedded-strict\n' > "$t/win-workdir/stage3-route"
    printf 'archive\n' > "$t/win-workdir/lib/libstd.lib"
    ci_bootstrap_transport_pack "$t/root" "$t/win-workdir" "$t/win-workdir/stage3.exe" "$t/win-set" > "$t/win-pack.stdout"
    unpack_case win-set pass
    [ ! -e "$t/win-set-out/set/bootstrap-fixpoint/stage3.exe" ] &&
        [ ! -e "$t/win-set-out/set/bootstrap-fixpoint/stage3.obj" ] &&
        [ "$(ci_bootstrap_transport_sealed_digest "$t/win-set-out/set/sealed-outputs.sha256" bootstrap-fixpoint/stage3.obj)" = "$(ci_bootstrap_transport_sha256 "$t/win-workdir/stage3.obj")" ] ||
        cica_fail 'Windows slim bootstrap set layout changed'
    # A rebuild of the same bytes (other mtimes, another tar) has the same digest.
    set_repack() {
        mkdir -p "$t/$1-src" "$t/$1"
        tar -xf "$t/set/bootstrap-set.tar" -C "$t/$1-src"
    }
    set_repack_rehash() {
        (cd "$t/$1-src/set" && find bootstrap-fixpoint build-stage0 embedded-stdlib-tlci converged sealed-outputs.sha256 -type f -print0 |
            LC_ALL=C sort -z | xargs -0 sha256sum > SHA256SUMS)
    }
    set_repack_finish() {
        tar -cf "$t/$1/bootstrap-set.tar" -C "$t/$1-src" set
        if [ "${2:-keep}" = update ]; then
            ci_bootstrap_transport_set_digest "$t/$1-src/set" > "$t/$1/bootstrap-set.sha256"
        else
            cp "$t/set/bootstrap-set.sha256" "$t/$1/bootstrap-set.sha256"
        fi
    }
    set_repack same-contents
    find "$t/same-contents-src" -exec touch -d '2001-02-03 04:05:06' {} +
    set_repack_finish same-contents
    [ "$(ci_bootstrap_transport_sha256 "$t/same-contents/bootstrap-set.tar")" != \
        "$(ci_bootstrap_transport_sha256 "$t/set/bootstrap-set.tar")" ] || cica_fail 'repacked tar kept its bytes'
    unpack_case same-contents pass
    # A substituted set with a consistent SHA256SUMS fails the producer digest.
    set_repack substituted
    printf 'other compiler\n' > "$t/substituted-src/set/bootstrap-fixpoint/stage2"
    set_repack_rehash substituted
    set_repack_finish substituted
    unpack_case substituted rejected "differs from its producer's recorded digest"
    cp -R "$t/set" "$t/tampered-digest"
    printf 'tampered\n' | ci_compiler_artifact_sha256_stdin > "$t/tampered-digest/bootstrap-set.sha256"
    unpack_case tampered-digest rejected "differs from its producer's recorded digest"
    # A changed file fails the entry's own SHA256SUMS, and a file it does not
    # list would ride along unbound by the digest.
    set_repack tampered-entry
    printf 'other compiler\n' > "$t/tampered-entry-src/set/bootstrap-fixpoint/stage2"
    set_repack_finish tampered-entry
    unpack_case tampered-entry rejected 'fails its own SHA256SUMS'
    set_repack unlisted-file
    printf 'planted\n' > "$t/unlisted-file-src/set/bootstrap-fixpoint/lib/planted.a"
    set_repack_finish unlisted-file
    unpack_case unlisted-file rejected 'holds a file outside its SHA256SUMS'
    # Tampered sealed-outputs.sha256: raw tamper, rehashed tamper, mismatched stdlib
    # digest, malformed rows, and smuggled omitted files are all rejected.
    set_repack tampered-sealed-raw
    sed 's/^[0-9a-f]/0/' "$t/tampered-sealed-raw-src/set/sealed-outputs.sha256" |
        awk '{ if (NR == 1) $0 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff  bootstrap-fixpoint/stage3"; print }' \
        > "$t/tampered-sealed-raw.tmp"
    mv "$t/tampered-sealed-raw.tmp" "$t/tampered-sealed-raw-src/set/sealed-outputs.sha256"
    set_repack_finish tampered-sealed-raw
    unpack_case tampered-sealed-raw rejected 'fails its own SHA256SUMS'
    set_repack tampered-sealed-rehashed
    awk '{ if (NR == 3) $0 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff  bootstrap-fixpoint/stage3.s"; print }' \
        "$t/tampered-sealed-rehashed-src/set/sealed-outputs.sha256" > "$t/tampered-sealed-rehashed.tmp"
    mv "$t/tampered-sealed-rehashed.tmp" "$t/tampered-sealed-rehashed-src/set/sealed-outputs.sha256"
    set_repack_rehash tampered-sealed-rehashed
    set_repack_finish tampered-sealed-rehashed
    unpack_case tampered-sealed-rehashed rejected "differs from its producer's recorded digest"
    set_repack tampered-sealed-stdlib
    awk '{ if (NR == 4) $0 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff  embedded-stdlib-tlci/stdlib.tlci"; print }' \
        "$t/tampered-sealed-stdlib-src/set/sealed-outputs.sha256" > "$t/tampered-sealed-stdlib.tmp"
    mv "$t/tampered-sealed-stdlib.tmp" "$t/tampered-sealed-stdlib-src/set/sealed-outputs.sha256"
    set_repack_rehash tampered-sealed-stdlib
    set_repack_finish tampered-sealed-stdlib update
    unpack_case tampered-sealed-stdlib rejected 'carried stage2 stdlib.tlci differs from sealed digest'
    set_repack tampered-sealed-malformed
    sed '$d' "$t/tampered-sealed-malformed-src/set/sealed-outputs.sha256" > "$t/tampered-sealed-malformed.tmp"
    mv "$t/tampered-sealed-malformed.tmp" "$t/tampered-sealed-malformed-src/set/sealed-outputs.sha256"
    set_repack_rehash tampered-sealed-malformed
    set_repack_finish tampered-sealed-malformed update
    unpack_case tampered-sealed-malformed rejected 'missing or malformed sealed output digests'
    set_repack smuggled-omitted-file
    printf 'smuggled\n' > "$t/smuggled-omitted-file-src/set/bootstrap-fixpoint/stage3.s"
    set_repack_rehash smuggled-omitted-file
    set_repack_finish smuggled-omitted-file update
    unpack_case smuggled-omitted-file rejected 'unexpectedly contains bootstrap-fixpoint/stage3.s'
    # Producer pack refuses stage4 fallback and mismatched fixpoint/stdlib inputs.
    if ci_bootstrap_transport_pack "$t/root" "$t/workdir" "$t/workdir/stage4" "$t/stage4" > "$t/stage4.stdout"; then
        cica_fail 'a stage4 fallback was packed'
    fi
    grep -q 'stage4 fallback fixpoint is never transported' "$t/stage4.stdout" || cica_fail 'stage4 pack refusal reason changed'
    record_result bootstrap-transport-stage4-not-packed rejected
    cp -R "$t/workdir" "$t/workdir-bad-asm"
    printf 'mismatch\n' > "$t/workdir-bad-asm/stage2.s"
    if ci_bootstrap_transport_pack "$t/root" "$t/workdir-bad-asm" "$t/workdir-bad-asm/stage3" "$t/bad-asm" > "$t/bad-asm.stdout" 2> "$t/bad-asm.stderr"; then
        cica_fail 'unconverged stage2.s/stage3.s was packed'
    fi
    record_result bootstrap-transport-unconverged-asm-not-packed rejected
    printf 'other\n' >> "$t/root/src/main.tl"
    git -C "$t/root" -c user.name=fixture -c user.email=fixture@example.invalid commit -qam other
    cp -R "$t/set" "$t/other-head"
    unpack_case other-head rejected 'built from another HEAD or tree'
    # Deadlock-free sibling wait decision: strict total order across all 4 lanes
    # and delta boundary cases. For every delta d, exactly one lane of each host
    # pair waits and the other builds.
    expect_wait() {
        _ew_lane=$1 _ew_status=$2 _ew_delta=$3 _ew_want=$4
        if ci_bootstrap_transport_should_wait "$_ew_lane" "$_ew_status" "$_ew_delta"; then
            _ew_got=wait
        else
            _ew_got=build
        fi
        [ "$_ew_got" = "$_ew_want" ] ||
            cica_fail "wait decision mismatch for lane=$_ew_lane status=$_ew_status delta=$_ew_delta: got $_ew_got want $_ew_want"
    }
    for d in -1000 -360 -181 -180 -179 -1 0 1 179 180 181 360 1000; do
        neg=$((-d))
        if [ "$d" -ge 180 ]; then w_fast=wait; else w_fast=build; fi
        if [ "$neg" -gt -180 ]; then w_slow=wait; else w_slow=build; fi
        expect_wait linux-1 in_progress "$d" "$w_fast"
        expect_wait linux-2 in_progress "$neg" "$w_slow"
        expect_wait windows-2 in_progress "$d" "$w_fast"
        expect_wait windows-1 in_progress "$neg" "$w_slow"
        [ "$w_fast" != "$w_slow" ] || cica_fail "wait symmetry violated at delta=$d"
    done
    for lane in linux-1 linux-2 windows-1 windows-2; do
        for status in queued waiting pending completed ''; do
            expect_wait "$lane" "$status" 0 build
            expect_wait "$lane" "$status" 500 build
        done
        for bad_delta in '' '-' abc '--1' '1-2'; do
            expect_wait "$lane" in_progress "$bad_delta" build
        done
    done
    [ "$(ci_bootstrap_transport_max_wait_seconds linux-1)" = 480 ] &&
        [ "$(ci_bootstrap_transport_max_wait_seconds linux-2)" = 480 ] &&
        [ "$(ci_bootstrap_transport_max_wait_seconds windows-1)" = 600 ] &&
        [ "$(ci_bootstrap_transport_max_wait_seconds windows-2)" = 600 ] ||
        cica_fail 'sibling poll cap seconds changed'
    record_result bootstrap-transport-wait-symmetry pass
    # End-to-end sibling polling with fake gh and sleep (zero wall-clock wait):
    # (1) waiting lane downloads when artifact appears on a later poll,
    # (2) waiting lane exits immediately when sibling finishes without artifact,
    # (3) builder lane does not wait when delta < 180.
    poll_bin=$t/poll-bin
    mkdir -p "$poll_bin"
    cat > "$poll_bin/gh" <<'EOF'
#!/usr/bin/env sh
set -eu
shift # api
endpoint=$1
case "$endpoint" in
    *"/attempts/"*"/jobs"*)
        jc=$(cat "$POLL_JOBS_COUNT" 2>/dev/null || printf 0)
        jc=$((jc + 1))
        printf '%s\n' "$jc" > "$POLL_JOBS_COUNT"
        if [ "$jc" -ge "${POLL_COMPLETE_ON_JOB_CALL:-999}" ]; then
            cat "$POLL_JOBS_DONE"
        else
            cat "$POLL_JOBS_ACTIVE"
        fi
        ;;
    *"/artifacts?name="*)
        ac=$(cat "$POLL_ART_COUNT" 2>/dev/null || printf 0)
        ac=$((ac + 1))
        printf '%s\n' "$ac" > "$POLL_ART_COUNT"
        if [ "$ac" -ge "${POLL_ART_READY_ON:-999}" ]; then
            printf '4242\n'
        fi
        ;;
    *"/artifacts/4242/zip")
        cat "$POLL_ZIP"
        ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$poll_bin/gh"
    cat > "$poll_bin/sleep" <<'EOF'
#!/usr/bin/env sh
printf '%s\n' "$1" >> "$POLL_SLEEP_LOG"
EOF
    chmod +x "$poll_bin/sleep"
    cat > "$poll_bin/unzip" <<'EOF'
#!/usr/bin/env sh
set -eu
dest=
while [ "$#" -gt 0 ]; do
    if [ "$1" = -d ]; then dest=$2; shift 2; else shift; fi
done
cp "$POLL_SET_TAR" "$dest/bootstrap-set.tar"
cp "$POLL_SET_SHA" "$dest/bootstrap-set.sha256"
EOF
    chmod +x "$poll_bin/unzip"
    printf 'zip-payload\n' > "$t/fake.zip"
    run_poll_case() {
        _rpc_name=$1 _rpc_lane=$2 _rpc_sib=$3 _rpc_my_start=$4 _rpc_sib_start=$5 \
            _rpc_art_on=$6 _rpc_done_on=$7 _rpc_expect=$8
        _rpc_dir=$t/poll-$_rpc_name
        mkdir -p "$_rpc_dir"
        cica_jq -nS --arg my "CI lane $_rpc_lane" --arg sib "CI lane $_rpc_sib" \
            --arg mt "$_rpc_my_start" --arg st "$_rpc_sib_start" \
            '{jobs:[{name:$my,status:"in_progress",started_at:$mt},{name:$sib,status:"in_progress",started_at:$st}]}' \
            > "$_rpc_dir/jobs-active.json"
        cica_jq -nS --arg my "CI lane $_rpc_lane" --arg sib "CI lane $_rpc_sib" \
            --arg mt "$_rpc_my_start" --arg st "$_rpc_sib_start" \
            '{jobs:[{name:$my,status:"in_progress",started_at:$mt},{name:$sib,status:"completed",started_at:$st}]}' \
            > "$_rpc_dir/jobs-done.json"
        : > "$_rpc_dir/sleeps"
        _rpc_rc=0
        (
            PATH="$poll_bin:$PATH"; export PATH
            GITHUB_REPOSITORY=owner/repo GITHUB_RUN_ID=1234 GITHUB_RUN_ATTEMPT=2
            TYPELISP_CI_LANE=$_rpc_lane
            POLL_JOBS_COUNT="$_rpc_dir/jcount" POLL_ART_COUNT="$_rpc_dir/acount"
            POLL_JOBS_ACTIVE="$_rpc_dir/jobs-active.json" POLL_JOBS_DONE="$_rpc_dir/jobs-done.json"
            POLL_ART_READY_ON="$_rpc_art_on" POLL_COMPLETE_ON_JOB_CALL="$_rpc_done_on"
            POLL_ZIP="$t/fake.zip" POLL_SLEEP_LOG="$_rpc_dir/sleeps"
            POLL_SET_TAR="$t/set/bootstrap-set.tar" POLL_SET_SHA="$t/set/bootstrap-set.sha256"
            export GITHUB_REPOSITORY GITHUB_RUN_ID GITHUB_RUN_ATTEMPT TYPELISP_CI_LANE \
                POLL_JOBS_COUNT POLL_ART_COUNT POLL_JOBS_ACTIVE POLL_JOBS_DONE \
                POLL_ART_READY_ON POLL_COMPLETE_ON_JOB_CALL POLL_ZIP POLL_SLEEP_LOG \
                POLL_SET_TAR POLL_SET_SHA
            ci_bootstrap_transport_fetch "$_rpc_dir/import"
        ) > "$_rpc_dir/stdout" 2> "$_rpc_dir/stderr" || _rpc_rc=$?
        if [ "$_rpc_expect" = hit ]; then
            [ "$_rpc_rc" -eq 0 ] || { cat "$_rpc_dir/stdout" "$_rpc_dir/stderr" >&2; cica_fail "poll $_rpc_name missed"; }
        else
            [ "$_rpc_rc" -ne 0 ] || cica_fail "poll $_rpc_name unexpectedly hit"
        fi
        record_result "bootstrap-transport-poll-$_rpc_name" pass
    }
    run_poll_case linux2-waits-and-hits linux-2 linux-1 2026-10-27T00:00:00Z 2026-10-27T00:00:00Z 3 999 hit
    [ "$(wc -l < "$t/poll-linux2-waits-and-hits/sleeps" | tr -d ' ')" = 2 ] || cica_fail 'linux-2 did not poll twice before hit'
    run_poll_case windows1-exits-on-sibling-complete windows-1 windows-2 2026-10-27T00:00:00Z 2026-10-27T00:00:00Z 999 2 miss
    [ "$(wc -l < "$t/poll-windows1-exits-on-sibling-complete/sleeps" | tr -d ' ')" = 4 ] || cica_fail 'windows-1 did not exit on first 60s recheck'
    run_poll_case linux1-builds-immediately linux-1 linux-2 2026-10-27T00:02:59Z 2026-10-27T00:00:00Z 2 999 miss
    [ ! -s "$t/poll-linux1-builds-immediately/sleeps" ] || cica_fail 'linux-1 waited despite delta=179'
    run_poll_case windows2-waits-when-late windows-2 windows-1 2026-10-27T00:03:00Z 2026-10-27T00:00:00Z 2 999 hit
    [ "$(wc -l < "$t/poll-windows2-waits-when-late/sleeps" | tr -d ' ')" = 1 ] || cica_fail 'windows-2 did not wait at delta=180'
)
cica_jq -sS '{schema:4,status:"pass",cases:.}' "$work/results.jsonl" > "$work/self-test.json"
printf 'ci-compiler-artifact self-tests passed: %s cases\n' "$(jq '.cases|length' "$work/self-test.json")"
