#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-stage0-lzss.sh"
. "$ROOT/scripts/lib-ci-timing.sh"

work=$(mktemp -d "${TMPDIR:-${TEMP:-/tmp}}/tl-lzss-scanner.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
tab=$(printf '\t')

compiler=${TYPELISP_BIN:-$ROOT/target/bootstrap-fixpoint/stage2}
if [ ! -x "$compiler" ]; then
    echo "stage0 LZSS scanner: no compiler to build fixtures with ($compiler)" >&2
    exit 2
fi

start_phase() {
    if ci_timing_enabled; then
        ci_timing_set_now_ms
        phase_start=$CI_TIMING_NOW_MS
    fi
}

finish_phase() {
    if ci_timing_enabled; then
        ci_timing_set_now_ms
        ci_timing_record_elapsed "$1" "$2" "$((CI_TIMING_NOW_MS - phase_start))" 0
    fi
}

start_phase
STAGE0_PAYLOAD_SCANNER=${STAGE0_PAYLOAD_SCANNER:-$(stage0_payload_scanner "$compiler")}
export STAGE0_PAYLOAD_SCANNER
finish_phase fixtures scanner-build

# Bind the four byte streams to their source symbols via the literal descriptor
# relocations. Unwind records and unrelated .byte directives are outside those
# labels. Both compilers must emit exactly the same bytes for each binding.
compile_frames() {
    dir=$1
    printf A > "$dir/a.txt"
    printf 'hello hello hello world' > "$dir/text.txt"
    printf AAAA > "$dir/aaaa.txt"
    printf B > "$dir/b.txt"
    cat > "$dir/payloads.tl" <<'SOURCE'
(include-str-lzss a "a.txt")
(include-str-lzss text "text.txt")
(include-str-lzss aaaa "aaaa.txt")
(include-str-lzss b "b.txt")
(define (main) : i64 0)
SOURCE
    for target in linux-x86_64 windows-x86_64; do
        "$compiler" compile "$dir/payloads.tl" -o "$dir/payloads.s" \
            --target "$target" --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
            --opt-level 0 --no-prebuilt-stdlib >/dev/null
        awk '
            { sub(/\r$/, "") }
            /^_tl_payloads_(a|text|aaaa|b):[[:space:]]*$/ {
                name = $1
                sub(/^_tl_payloads_/, "", name)
                sub(/:$/, "", name)
                if (name in references || getline <= 0 || $1 != ".quad" || $2 !~ /^[.]L_tl_bin_/) exit 1
                sub(/\r$/, "", $2)
                references[name] = $2
                sub(/^[.]L_tl_bin_/, ".L_tl_bin_data_", references[name])
                next
            }
            /^[.]L_tl_bin_data_[^:]+:[[:space:]]*$/ {
                label = $1
                sub(/:$/, "", label)
                if (seen[label]++) exit 1
                frame_count++
                next
            }
            label != "" && $1 == ".byte" {
                sub(/^[[:space:]]*\.byte[[:space:]]+/, "")
                count = split($0, bytes, ",")
                for (i = 1; i <= count; i++) {
                    if (bytes[i] !~ /^[[:space:]]*[0-9]+[[:space:]]*$/ || bytes[i] + 0 > 255)
                        exit 1
                    data[label] = data[label] sprintf("\\0%03o", bytes[i])
                }
                next
            }
            { label = "" }
            END {
                if (frame_count != 4) exit 1
                split("a text aaaa b", names, " ")
                for (i = 1; i <= 4; i++) {
                    name = names[i]
                    label = references[name]
                    if (label == "" || used[label]++ || data[label] == "") exit 1
                    print name "\t" data[label]
                }
            }
        ' "$dir/payloads.s" > "$dir/$target.tsv"
    done
    cmp "$dir/linux-x86_64.tsv" "$dir/windows-x86_64.tsv"
    while IFS="$tab" read -r name bytes; do
        printf '%b' "$bytes" > "$dir/frame-$name"
    done < "$dir/linux-x86_64.tsv"
}

analyzer_case() {
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$dir/cases.tsv"
}

expect_report() {
    printf '%s\t0\t%s\n' "$1" "$2" >> "$dir/expected.tsv"
}

expect_rejection() {
    printf '%s\t1\t%s\n' "$1" "$2" >> "$dir/expected.tsv"
}

verify_analyzer_cases() {
    dir=$1
    printf 'A' > "$dir/payload.txt"
    printf 'AAAA' > "$dir/catalog.tsv"
    printf 'B' > "$dir/catalog2.tsv"
    printf 'X' > "$dir/image.bin"
    printf '(include-str-lzss payload "payload.txt")\n' > "$dir/manifest.tl"
    printf '(include-str-lzss\n  catalog\n  "catalog.tsv")\n' > "$dir/catalog.tl"
    printf '(include-str catalog "catalog.tsv")\n' > "$dir/skip-catalog.tl"
    printf '(include-str-lzss catalog "../stdlib/target/tl-lzss-scanner-missing-catalog.tsv")\n' \
        > "$dir/missing-catalog.tl"
    printf '(include-str-lzss payload "payload.txt")\n (\n include-bin image "image.bin.tlch") ; image\n' \
        > "$dir/manifest-tlch.tl"
    : > "$dir/cases.tsv"
    : > "$dir/expected.tsv"

    analyzer_case inventory analyzer-two manifest.tl catalog.tl
    expect_report inventory "embedded_stdlib_manifest_lzss_declarations${tab}1"
    expect_report inventory "other_compiler_owned_lzss_declarations${tab}1"
    expect_report inventory "lzss_payload_streams${tab}2"
    expect_report inventory "lzss_v3_streams${tab}2"
    expect_report inventory "lzss_raw_bytes${tab}5"
    expect_report inventory "other_compiler_owned${tab}1${tab}4"

    analyzer_case missing-frame frame-a manifest.tl catalog.tl
    expect_rejection missing-frame 'found 1'
    analyzer_case extra-frame analyzer-extra manifest.tl catalog.tl
    expect_rejection extra-frame 'found 3'
    analyzer_case zero-frames analyzer-zero manifest.tl catalog.tl
    expect_rejection zero-frames 'found 0'
    analyzer_case missing-declaration analyzer-two manifest.tl skip-catalog.tl
    expect_rejection missing-declaration 'expected 1 compiler-owned LZSS payloads'

    for layout in trailing-comment indented newline-after-open same-line comments-between; do
        case "$layout" in
            trailing-comment) first='(include-str-lzss catalog "catalog.tsv") ; one' ;;
            indented) first='  (include-str-lzss catalog "catalog.tsv")' ;;
            newline-after-open) first='(\n include-str-lzss catalog "catalog.tsv")' ;;
            same-line) first='(include-str-lzss catalog "catalog.tsv") ' ;;
            comments-between) first='( ; head\n include-str-lzss ; name\n catalog ; path\n "catalog.tsv" ; close\n )' ;;
        esac
        {
            printf '%b' "$first"
            [ "$layout" = same-line ] || printf '\n'
            printf '(include-str-lzss catalog2 "catalog2.tsv")\n'
            printf '; (include-str-lzss decoy "absent")\n'
            printf '(define decoy : String "(include-str-lzss x \\"absent\\")")\n'
            printf "(define open-char : char '(')\n(define close-char : char ')')\n"
        } > "$dir/$layout.tl"
        analyzer_case "$layout-missing" analyzer-layout-missing manifest.tl "$layout.tl"
        expect_rejection "$layout-missing" 'expected 3 compiler-owned LZSS payloads'
        analyzer_case "$layout-complete" analyzer-layout-complete manifest.tl "$layout.tl"
        expect_report "$layout-complete" "other_compiler_owned_lzss_declarations${tab}2"
    done

    # A target component outside this checkout's target/ does not make a
    # missing input generated, even under the nested target temp root.
    analyzer_case missing-catalog-input analyzer-two manifest.tl missing-catalog.tl
    expect_rejection missing-catalog-input 'payload not found'
    analyzer_case envelope analyzer-envelope manifest-tlch.tl catalog.tl
    expect_report envelope "tlci_envelope_raw_bytes${tab}176"

    scripts/analyze-stage0-size.sh --payload-batch "$dir/cases.tsv" "$dir/reports"
    mkdir "$dir/bin"
    cat > "$dir/bin/llvm-readobj" <<'SECTION_READER'
#!/usr/bin/env sh
printf '%s\n' 'Format: scanner-fixture' 'Section {' '  Name: .data' \
    '  RawDataSize: 1' '  VirtualSize: 1' '}'
SECTION_READER
    chmod +x "$dir/bin/llvm-readobj"
    # Exercise the complete section-reader and report entry point in each root
    # and compare its payload report with the batch entry point.
    PATH="$dir/bin:$PATH" TMPDIR="$dir" scripts/analyze-stage0-size.sh \
        --embedded-stdlib "$dir/manifest.tl" --compiler-sources "$dir/catalog.tl" \
        "$dir/analyzer-two" > "$dir/cli.out"
    sed -n '/^all_compiler_owned_payloads$/,$p' "$dir/cli.out" > "$dir/cli-payload.out"
    cmp "$dir/cli-payload.out" "$dir/reports/inventory.out"

    ANALYZER_RESULTS="$dir/reports" awk -F '\t' '
        {
            base = ENVIRON["ANALYZER_RESULTS"] "/" $1
            status_path = base ".status"
            read_status = (getline status < status_path)
            close(status_path)
            path = base ($2 == 0 ? ".out" : ".err")
            needle = substr($0, length($1) + length($2) + 3)
            found = 0
            if (read_status == 1 && status == $2) {
                while ((getline line < path) > 0)
                    if ($2 == 0 ? line == needle : index(line, needle) > 0) found = 1
            }
            close(path)
            if (!found) {
                print "analyzer fixture " $1 ": expected exit " $2 " and " needle > "/dev/stderr"
                failed = 1
            }
        }
        END { exit failed }
    ' "$dir/expected.tsv"
}

run_fixtures() {
    fixture_dir=$1
    root_mode=$2
    start_phase
    compile_frames "$fixture_dir"
    finish_phase "$root_mode" fixture-compilation

    start_phase
    "$STAGE0_PAYLOAD_SCANNER" "$fixture_dir" fixtures
    finish_phase "$root_mode" native-fixtures

    start_phase
    verify_analyzer_cases "$fixture_dir"
    finish_phase "$root_mode" analyzer-fixtures
}

run_fixtures "$work" default-temp
mkdir "$work/target"
nested=$(mktemp -d "$work/target/tl-lzss-scanner.XXXXXX")
run_fixtures "$nested" target-temp
echo 'stage0 LZSS/TLCH scanner formats and malformed payloads passed'
