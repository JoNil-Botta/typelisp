#!/usr/bin/env sh
set -eu

# analyze-stage0-size.sh - linked stage0 binary size and embedded stdlib report.
#
# This reports file bytes, linked section raw sizes, optional stripped/section
# delta attribution against a base binary, and compressed/expanded
# compiler-owned payload bytes.

usage() {
    cat >&2 <<'EOF'
usage: scripts/analyze-stage0-size.sh [options] <stage0-binary>
       scripts/analyze-stage0-size.sh --self-test

Options:
  --embedded-stdlib <file>     payload build-input declaration file to count
                               (default: the embedded stdlib payload module)
  --compiler-sources <files>   other compiler source files to inventory
                               (default: all top-level src/*.tl modules)
  --compare-base <base-binary> compare against a base binary and print the
                               stage0_size_delta attribution table (measures
                               stripped copies on ELF, raw PE on Windows;
                               never modifies input binaries)
  --max-delta-bytes <N>        require --compare-base; exit non-zero if
                               candidate_stripped - base_stripped > N
  --self-test                  run self-tests for delta attribution and ratchet

Batch payload reports: scripts/analyze-stage0-size.sh --payload-batch <cases.tsv> <new-output-dir>
The section report uses llvm-readobj when available, then readelf, then objdump.
It reports only the supplied binary format; Linux and Windows binaries can be
measured independently on hosts with a compatible section reader.
EOF
}

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-stage0-declarations.sh"
. "$ROOT/scripts/lib-stage0-lzss.sh"

tab=$(printf '\t')

# Batch the payload portion of the report. Each manifest row gives a case ID,
# binary, embedded declaration source and compiler declaration source. Paths
# are relative to the manifest's directory and statuses are per case.
if [ "${1:-}" = --payload-batch ]; then
    [ "$#" -eq 3 ] || { usage >&2; exit 2; }
    batch_root=$(CDPATH= cd -- "$(dirname -- "$2")" && pwd)
    batch_input="$batch_root/${2##*/}"
    reports=$3
    mkdir -- "$reports"
    : > "$reports/scanner-input.tsv"
    : > "$reports/source-list.tsv"
    : > "$reports/case-list.tsv"
    while IFS="$tab" read -r id binary manifest sources extra || [ -n "$id" ]; do
        case "$id" in
            '' | *[!A-Za-z0-9_-]*) echo "invalid payload batch case: $id" >&2; exit 2 ;;
        esac
        if [ -z "$binary" ] || [ -z "$manifest" ] || [ -z "$sources" ] || [ -n "$extra" ]; then
            echo "invalid payload batch row: $id" >&2
            exit 2
        fi
        printf '%s\t%s\n' "$id" "$binary" >> "$reports/scanner-input.tsv"
        printf '%s\tmanifest\t%s\n%s\tcompiler\t%s\n' \
            "$id" "$batch_root/$manifest" "$id" "$batch_root/$sources" >> "$reports/source-list.tsv"
        printf '%s\t%s\t%s\n' "$id" "$batch_root/$manifest" "$batch_root/$sources" >> "$reports/case-list.tsv"
    done < "$batch_input"
    [ -s "$reports/case-list.tsv" ] || { echo "empty payload batch" >&2; exit 2; }
    scanner=${STAGE0_PAYLOAD_SCANNER:-}
    if [ -z "$scanner" ]; then scanner=$(stage0_payload_scanner); fi
    "$scanner" "$reports/scanner-input.tsv" batch "$batch_root" > "$reports/scanner-results.tsv"
    stage0_payload_reports "$reports/scanner-results.tsv" "$reports/source-list.tsv" \
        "$reports/case-list.tsv" "$reports"
    exit 0
fi

write_elf_fixture() {
    _wef_path=$1
    _wef_stripped_size=$2
    _wef_total_size=$3
    printf '\177ELFSIZE=%s\n' "$_wef_stripped_size" > "$_wef_path"
    _wef_have=$(wc -c < "$_wef_path" | tr -d ' \t\r\n')
    _wef_pad=$((_wef_total_size - _wef_have))
    head -c "$_wef_pad" /dev/zero | tr '\0' 'A' >> "$_wef_path"
}

write_pe_fixture() {
    _wpf_path=$1
    _wpf_total_size=$2
    printf 'MZPE\n' > "$_wpf_path"
    _wpf_have=$(wc -c < "$_wpf_path" | tr -d ' \t\r\n')
    _wpf_pad=$((_wpf_total_size - _wpf_have))
    head -c "$_wpf_pad" /dev/zero | tr '\0' 'P' >> "$_wpf_path"
}

run_self_test() {
    _st_root=${TMPDIR:-${TEMP:-$ROOT/target/exp/analyze-stage0-size-self-test}}
    mkdir -p "$_st_root"
    _st_work=$(mktemp -d "$_st_root/tl-analyze-stage0-size-selftest.XXXXXX")
    trap 'rm -rf "$_st_work"' EXIT HUP INT TERM

    mkdir -p "$_st_work/bin"
    printf 'A' > "$_st_work/payload.txt"
    printf '(include-str-lzss payload "payload.txt")\n' > "$_st_work/manifest.tl"
    {
        printf '; line 1\n'
        printf '; line 2\n'
        printf '; line 3\n'
        printf '; line 4\n'
        printf '; line 5\n'
        printf '; line 6\n'
        printf '; line 7\n'
        printf '; line 8\n'
        printf '; line 9\n'
        printf '(define (main) : i64 0)\n'
    } > "$_st_work/compiler.tl"

    cat > "$_st_work/bin/fake-scanner" <<'EOF'
#!/usr/bin/env sh
printf '1 4 10 1 1 0 0 0 0\n'
EOF
    chmod +x "$_st_work/bin/fake-scanner"

    cat > "$_st_work/bin/strip" <<'EOF'
#!/usr/bin/env sh
set -eu
target=$1
magic=$(LC_ALL=C od -An -tx1 -N4 "$target" 2>/dev/null | tr -d ' \t\r\n')
if [ "$magic" != "7f454c46" ]; then
    echo "strip must not be invoked on non-ELF input: $target" >&2
    exit 99
fi
size=$(LC_ALL=C sed -n '1s/.*SIZE=\([0-9][0-9]*\).*/\1/p' "$target")
[ -n "$size" ] || { echo "missing SIZE tag in fixture: $target" >&2; exit 1; }
head -c "$size" "$target" > "$target.stripped"
mv -f "$target.stripped" "$target"
EOF
    chmod +x "$_st_work/bin/strip"

    cat > "$_st_work/bin/llvm-readobj" <<'EOF'
#!/usr/bin/env sh
set -eu
[ "${1:-}" = "--sections" ] || exit 2
bin=$2
bytes=$(wc -c < "$bin" | tr -d ' \t\r\n')
case "$bytes" in
    1000)
        cat <<'OUT'
Format: elf64-x86-64
Section {
  Name:  (0)
  Type: SHT_NULL (0x0)
  Size: 0
}
Section {
  Name: .text (1)
  Type: SHT_PROGBITS (0x1)
  Size: 600
}
Section {
  Name: .rodata (7)
  Type: SHT_PROGBITS (0x1)
  Size: 200
}
Section {
  Name: tl_abort_sites (15)
  Type: SHT_PROGBITS (0x1)
  Size: 100
}
Section {
  Name: .data (30)
  Type: SHT_PROGBITS (0x1)
  Size: 100
}
Section {
  Name: .bss (36)
  Type: SHT_NOBITS (0x8)
  Size: 64
}
OUT
        ;;
    1500)
        cat <<'OUT'
Format: elf64-x86-64
Section {
  Name: .text (1)
  Type: SHT_PROGBITS (0x1)
  Size: 600
}
Section {
  Name: .rodata (7)
  Type: SHT_PROGBITS (0x1)
  Size: 200
}
Section {
  Name: tl_abort_sites (15)
  Type: SHT_PROGBITS (0x1)
  Size: 100
}
Section {
  Name: .data (30)
  Type: SHT_PROGBITS (0x1)
  Size: 100
}
Section {
  Name: .symtab (36)
  Type: SHT_SYMTAB (0x2)
  Size: 300
}
Section {
  Name: .strtab (44)
  Type: SHT_STRTAB (0x3)
  Size: 200
}
OUT
        ;;
    1250)
        cat <<'OUT'
Format: elf64-x86-64
Section {
  Name: .text (1)
  Type: SHT_PROGBITS (0x1)
  Size: 750
}
Section {
  Name: .rodata (7)
  Type: SHT_PROGBITS (0x1)
  Size: 180
}
Section {
  Name: tl_abort_sites (15)
  Type: SHT_PROGBITS (0x1)
  Size: 220
}
Section {
  Name: .data (30)
  Type: SHT_PROGBITS (0x1)
  Size: 100
}
OUT
        ;;
    1550)
        cat <<'OUT'
Format: elf64-x86-64
Section {
  Name: .text (1)
  Type: SHT_PROGBITS (0x1)
  Size: 750
}
Section {
  Name: .rodata (7)
  Type: SHT_PROGBITS (0x1)
  Size: 180
}
Section {
  Name: tl_abort_sites (15)
  Type: SHT_PROGBITS (0x1)
  Size: 220
}
Section {
  Name: .data (30)
  Type: SHT_PROGBITS (0x1)
  Size: 100
}
Section {
  Name: .symtab (36)
  Type: SHT_SYMTAB (0x2)
  Size: 300
}
OUT
        ;;
    2000)
        cat <<'OUT'
Format: COFF-x86-64
Section {
  Name: .text (1)
  RawDataSize: 1000
  VirtualSize: 980
}
Section {
  Name: .rdata (2)
  RawDataSize: 400
  VirtualSize: 390
}
Section {
  Name: .rdata$TLAS (3)
  RawDataSize: 150
  VirtualSize: 150
}
Section {
  Name: .pdata (4)
  RawDataSize: 200
  VirtualSize: 200
}
Section {
  Name: .xdata (5)
  RawDataSize: 150
  VirtualSize: 150
}
Section {
  Name: .data (6)
  RawDataSize: 100
  VirtualSize: 100
}
OUT
        ;;
    2300)
        cat <<'OUT'
Format: COFF-x86-64
Section {
  Name: .text (1)
  RawDataSize: 1050
  VirtualSize: 1040
}
Section {
  Name: .rdata (2)
  RawDataSize: 380
  VirtualSize: 375
}
Section {
  Name: .rdata$TLAS (3)
  RawDataSize: 230
  VirtualSize: 230
}
Section {
  Name: .pdata (4)
  RawDataSize: 390
  VirtualSize: 390
}
Section {
  Name: .xdata (5)
  RawDataSize: 150
  VirtualSize: 150
}
Section {
  Name: .data (6)
  RawDataSize: 100
  VirtualSize: 100
}
OUT
        ;;
    *)
        echo "unexpected fixture byte count: $bytes" >&2
        exit 1
        ;;
esac
EOF
    chmod +x "$_st_work/bin/llvm-readobj"

    write_elf_fixture "$_st_work/base.elf" 1000 1000
    write_elf_fixture "$_st_work/same-unstripped.elf" 1000 1500
    write_elf_fixture "$_st_work/grown.elf" 1250 1550
    write_pe_fixture "$_st_work/base.exe" 2000
    write_pe_fixture "$_st_work/cand.exe" 2300

    cp "$_st_work/base.elf" "$_st_work/base.elf.orig"
    cp "$_st_work/same-unstripped.elf" "$_st_work/same-unstripped.elf.orig"
    cp "$_st_work/grown.elf" "$_st_work/grown.elf.orig"
    cp "$_st_work/base.exe" "$_st_work/base.exe.orig"
    cp "$_st_work/cand.exe" "$_st_work/cand.exe.orig"

    # 1. Argument validation checks.
    if PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
            TMPDIR="$_st_work" "$0" --max-delta-bytes 0 \
            --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
            "$_st_work/base.elf" > "$_st_work/no-base.out" 2>&1; then
        echo "[analyze-stage0-size self-test] --max-delta-bytes without --compare-base unexpectedly passed" >&2
        return 1
    fi
    grep -F -- '--max-delta-bytes requires --compare-base' "$_st_work/no-base.out" >/dev/null

    if PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
            TMPDIR="$_st_work" "$0" --compare-base "$_st_work/base.elf" --max-delta-bytes 1.5 \
            --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
            "$_st_work/base.elf" > "$_st_work/bad-max.out" 2>&1; then
        echo "[analyze-stage0-size self-test] non-integer --max-delta-bytes unexpectedly passed" >&2
        return 1
    fi
    grep -F 'invalid --max-delta-bytes' "$_st_work/bad-max.out" >/dev/null

    if PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
            TMPDIR="$_st_work" "$0" --compare-base "$_st_work/missing.elf" \
            --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
            "$_st_work/base.elf" > "$_st_work/missing-base.out" 2>&1; then
        echo "[analyze-stage0-size self-test] missing --compare-base unexpectedly passed" >&2
        return 1
    fi

    # 2. Baseline mode (no --compare-base) preserves existing stdout schema without stage0_size_delta.
    PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
        TMPDIR="$_st_work" "$0" \
        --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
        "$_st_work/base.elf" > "$_st_work/plain.out"
    grep -Fx 'stage0_binary_size' "$_st_work/plain.out" >/dev/null
    grep -Fx 'section_raw_sizes' "$_st_work/plain.out" >/dev/null
    grep -Fx 'all_compiler_owned_payloads' "$_st_work/plain.out" >/dev/null
    if grep -Fx 'stage0_size_delta' "$_st_work/plain.out" >/dev/null; then
        echo "[analyze-stage0-size self-test] unexpected stage0_size_delta without --compare-base" >&2
        return 1
    fi

    # 3. Unstripped ELF vs stripped ELF with identical stripped size:
    #    stripped_bytes delta == 0, inputs untouched, .symtab/.strtab excluded from delta table.
    PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
        TMPDIR="$_st_work" "$0" \
        --compare-base "$_st_work/base.elf" --max-delta-bytes 0 \
        --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
        "$_st_work/same-unstripped.elf" > "$_st_work/same-unstripped.out"
    cmp "$_st_work/base.elf" "$_st_work/base.elf.orig"
    cmp "$_st_work/same-unstripped.elf" "$_st_work/same-unstripped.elf.orig"
    grep -Fx 'stage0_size_delta' "$_st_work/same-unstripped.out" >/dev/null
    grep -Fx "base_stripped_applied${tab}yes" "$_st_work/same-unstripped.out" >/dev/null
    grep -Fx "candidate_stripped_applied${tab}yes" "$_st_work/same-unstripped.out" >/dev/null
    grep -Fx "src_tl_lines${tab}10" "$_st_work/same-unstripped.out" >/dev/null
    grep -Fx "bytes_per_src_line${tab}100.0000" "$_st_work/same-unstripped.out" >/dev/null
    grep -Fx "text_bytes_per_src_line${tab}60.0000" "$_st_work/same-unstripped.out" >/dev/null
    grep -Fx "total_bytes${tab}1000${tab}1500${tab}500" "$_st_work/same-unstripped.out" >/dev/null
    grep -Fx "stripped_bytes${tab}1000${tab}1000${tab}0" "$_st_work/same-unstripped.out" >/dev/null
    sed -n '/^stage0_size_delta$/,/^$/p' "$_st_work/same-unstripped.out" > "$_st_work/same-delta.tsv"
    if grep -F '.symtab' "$_st_work/same-delta.tsv" >/dev/null; then
        echo "[analyze-stage0-size self-test] unstripped .symtab leaked into stage0_size_delta" >&2
        return 1
    fi
    grep -Fx ".text${tab}600${tab}600${tab}0" "$_st_work/same-delta.tsv" >/dev/null

    # 4. Grown ELF: verify |delta| desc sort order and --max-delta-bytes pass & fail.
    PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
        TMPDIR="$_st_work" "$0" \
        --compare-base "$_st_work/base.elf" --max-delta-bytes 250 \
        --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
        "$_st_work/grown.elf" > "$_st_work/grown-pass.out"
    cmp "$_st_work/grown.elf" "$_st_work/grown.elf.orig"
    grep -Fx "stripped_bytes${tab}1000${tab}1250${tab}250" "$_st_work/grown-pass.out" >/dev/null
    grep -Fx "bytes_per_src_line${tab}125.0000" "$_st_work/grown-pass.out" >/dev/null
    grep -Fx "text_bytes_per_src_line${tab}75.0000" "$_st_work/grown-pass.out" >/dev/null
    LC_ALL=C awk -F '\t' '
        /^stage0_size_delta$/ { in_delta = 1; next }
        in_delta && /^$/ { exit }
        in_delta && /^section\tbase_bytes\tcandidate_bytes\tdelta_bytes$/ { in_sec = 1; next }
        in_sec { print $1 "\t" $2 "\t" $3 "\t" $4 }
    ' "$_st_work/grown-pass.out" > "$_st_work/grown-sections.tsv"
    cat > "$_st_work/expected-grown-sections.tsv" <<EOF
.text${tab}600${tab}750${tab}150
tl_abort_sites${tab}100${tab}220${tab}120
.rodata${tab}200${tab}180${tab}-20
.data${tab}100${tab}100${tab}0
EOF
    cmp "$_st_work/grown-sections.tsv" "$_st_work/expected-grown-sections.tsv"

    if PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
            TMPDIR="$_st_work" "$0" \
            --compare-base "$_st_work/base.elf" --max-delta-bytes 249 \
            --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
            "$_st_work/grown.elf" > "$_st_work/grown-fail.out" 2> "$_st_work/grown-fail.err"; then
        echo "[analyze-stage0-size self-test] exceeding --max-delta-bytes unexpectedly passed" >&2
        return 1
    fi
    grep -F 'exceeding --max-delta-bytes 249 by 1 bytes' "$_st_work/grown-fail.err" >/dev/null
    grep -F 'top offending sections:' "$_st_work/grown-fail.err" >/dev/null
    grep -F ".text${tab}base=600${tab}candidate=750${tab}delta=+150" "$_st_work/grown-fail.err" >/dev/null
    grep -F "tl_abort_sites${tab}base=100${tab}candidate=220${tab}delta=+120" "$_st_work/grown-fail.err" >/dev/null
    if grep -F '.rodata' "$_st_work/grown-fail.err" >/dev/null; then
        echo "[analyze-stage0-size self-test] shrinking section .rodata listed as offending" >&2
        return 1
    fi

    # Negative --max-delta-bytes ratchet (enforcing size reduction).
    PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
        TMPDIR="$_st_work" "$0" \
        --compare-base "$_st_work/grown.elf" --max-delta-bytes -250 \
        --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
        "$_st_work/base.elf" > "$_st_work/shrink-pass.out"
    grep -Fx "stripped_bytes${tab}1250${tab}1000${tab}-250" "$_st_work/shrink-pass.out" >/dev/null

    if PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
            TMPDIR="$_st_work" "$0" \
            --compare-base "$_st_work/grown.elf" --max-delta-bytes -251 \
            --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
            "$_st_work/base.elf" > "$_st_work/shrink-fail.out" 2> "$_st_work/shrink-fail.err"; then
        echo "[analyze-stage0-size self-test] negative --max-delta-bytes violation unexpectedly passed" >&2
        return 1
    fi

    # 5. Windows PE fixture: raw bytes measured, strip never invoked, PE sections attributed.
    PATH="$_st_work/bin:$PATH" STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" \
        TMPDIR="$_st_work" "$0" \
        --compare-base "$_st_work/base.exe" --max-delta-bytes 300 \
        --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
        "$_st_work/cand.exe" > "$_st_work/pe.out"
    cmp "$_st_work/base.exe" "$_st_work/base.exe.orig"
    cmp "$_st_work/cand.exe" "$_st_work/cand.exe.orig"
    grep -Fx "base_stripped_applied${tab}no" "$_st_work/pe.out" >/dev/null
    grep -Fx "candidate_stripped_applied${tab}no" "$_st_work/pe.out" >/dev/null
    grep -Fx "total_bytes${tab}2000${tab}2300${tab}300" "$_st_work/pe.out" >/dev/null
    grep -Fx "stripped_bytes${tab}2000${tab}2300${tab}300" "$_st_work/pe.out" >/dev/null
    LC_ALL=C awk -F '\t' '
        /^stage0_size_delta$/ { in_delta = 1; next }
        in_delta && /^$/ { exit }
        in_delta && /^section\tbase_bytes\tcandidate_bytes\tdelta_bytes$/ { in_sec = 1; next }
        in_sec { print $1 "\t" $2 "\t" $3 "\t" $4 }
    ' "$_st_work/pe.out" > "$_st_work/pe-sections.tsv"
    cat > "$_st_work/expected-pe-sections.tsv" <<EOF
.pdata${tab}200${tab}390${tab}190
.rdata\$TLAS${tab}150${tab}230${tab}80
.text${tab}1000${tab}1050${tab}50
.rdata${tab}400${tab}380${tab}-20
.xdata${tab}150${tab}150${tab}0
.data${tab}100${tab}100${tab}0
EOF
    cmp "$_st_work/pe-sections.tsv" "$_st_work/expected-pe-sections.tsv"

    # 6. Native Linux real-ELF check when host as/ld/strip are present.
    if [ "$(uname -s)" = Linux ] && command -v as >/dev/null 2>&1 \
            && command -v ld >/dev/null 2>&1 && command -v strip >/dev/null 2>&1; then
        cat > "$_st_work/real-base.s" <<'ASM'
.section .text
.globl _start
_start:
    mov $60, %rax
    xor %rdi, %rdi
    syscall
.section .rodata
base_ro:
    .space 64, 1
.section tl_abort_sites,"a",@progbits
    .space 32, 2
.section .data
base_data:
    .space 16, 3
ASM
        cat > "$_st_work/real-cand.s" <<'ASM'
.section .text
.globl _start
_start:
    mov $60, %rax
    xor %rdi, %rdi
    syscall
.globl extra_symbol_one_for_unstripped_table
extra_symbol_one_for_unstripped_table:
.globl extra_symbol_two_for_unstripped_table
extra_symbol_two_for_unstripped_table:
.section .rodata
cand_ro:
    .space 64, 1
.section tl_abort_sites,"a",@progbits
    .space 32, 2
.section .data
cand_data:
    .space 16, 3
ASM
        as -o "$_st_work/real-base.o" "$_st_work/real-base.s"
        ld -s -o "$_st_work/real-base.elf" "$_st_work/real-base.o"
        as -o "$_st_work/real-cand.o" "$_st_work/real-cand.s"
        ld -o "$_st_work/real-cand.elf" "$_st_work/real-cand.o"
        cp "$_st_work/real-cand.elf" "$_st_work/real-cand.elf.orig"
        STAGE0_PAYLOAD_SCANNER="$_st_work/bin/fake-scanner" TMPDIR="$_st_work" "$0" \
            --compare-base "$_st_work/real-base.elf" --max-delta-bytes 0 \
            --embedded-stdlib "$_st_work/manifest.tl" --compiler-sources "$_st_work/compiler.tl" \
            "$_st_work/real-cand.elf" > "$_st_work/real.out"
        cmp "$_st_work/real-cand.elf" "$_st_work/real-cand.elf.orig"
        grep -Fx "stripped_bytes${tab}$(wc -c < "$_st_work/real-base.elf" | tr -d ' \t\r\n')${tab}$(wc -c < "$_st_work/real-base.elf" | tr -d ' \t\r\n')${tab}0" "$_st_work/real.out" >/dev/null
        grep -F "tl_abort_sites${tab}32${tab}32${tab}0" "$_st_work/real.out" >/dev/null
    fi

    echo "stage0 size analyzer self-tests passed"
}

if [ "${1:-}" = --self-test ]; then
    [ "$#" -eq 1 ] || { usage; exit 2; }
    run_self_test
    exit 0
fi

# Every compiler-owned compressed stream in the binary must be accounted for
# here or the stream counts below reject the report. Source fallback modules use
# LZSS frames, each coded after (and marked `+` for) one shared source
# dictionary frame that counts as one more stream with the dictionary's raw
# bytes; the generated TLCI catalog is one TLCH v5 stream
# envelope (100-byte header, packed 4-bit code-length model, then one stream
# whose first coded block is the trained shared dictionary that every group
# uses as its preset window). The envelope's compressed bytes count the
# dictionary; its expanded bytes count only the catalog groups.
EMBEDDED_STDLIB="src/compiler_embedded_stdlib_payload.tl src/compiler_embedded_stdlib_payload_dictionary.tl src/compiler_embedded_stdlib_tlci_payload.tl"
COMPILER_SOURCES="src/*.tl"
COMPARE_BASE=
MAX_DELTA_BYTES=
BINARY=

while [ "$#" -gt 0 ]; do
    case "$1" in
        --embedded-stdlib)
            shift
            [ "$#" -gt 0 ] || {
                usage
                exit 2
            }
            EMBEDDED_STDLIB=$1
            ;;
        --compiler-sources)
            shift
            [ "$#" -gt 0 ] || { usage; exit 2; }
            COMPILER_SOURCES=$1
            ;;
        --compare-base)
            shift
            [ "$#" -gt 0 ] || { usage; exit 2; }
            COMPARE_BASE=$1
            ;;
        --max-delta-bytes)
            shift
            [ "$#" -gt 0 ] || { usage; exit 2; }
            MAX_DELTA_BYTES=$1
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*)
            usage
            exit 2
            ;;
        *)
            if [ -n "$BINARY" ]; then
                usage
                exit 2
            fi
            BINARY=$1
            ;;
    esac
    shift
done

if [ -n "$MAX_DELTA_BYTES" ]; then
    if [ -z "$COMPARE_BASE" ]; then
        echo "stage0 size analyzer: --max-delta-bytes requires --compare-base" >&2
        exit 2
    fi
    case "$MAX_DELTA_BYTES" in
        -?*)
            _mdb_digits=${MAX_DELTA_BYTES#-}
            case "$_mdb_digits" in
                '' | *[!0-9]*)
                    echo "stage0 size analyzer: invalid --max-delta-bytes value: $MAX_DELTA_BYTES" >&2
                    exit 2
                    ;;
            esac
            ;;
        '' | *[!0-9]*)
            echo "stage0 size analyzer: invalid --max-delta-bytes value: $MAX_DELTA_BYTES" >&2
            exit 2
            ;;
    esac
fi

[ -n "$BINARY" ] || {
    usage
    exit 2
}
[ -f "$BINARY" ] || {
    echo "stage0 binary not found: $BINARY" >&2
    exit 1
}
[ -s "$BINARY" ] || {
    echo "stage0 binary is empty: $BINARY" >&2
    exit 1
}
if [ -n "$COMPARE_BASE" ]; then
    [ -f "$COMPARE_BASE" ] || {
        echo "stage0 compare-base binary not found: $COMPARE_BASE" >&2
        exit 1
    }
    [ -s "$COMPARE_BASE" ] || {
        echo "stage0 compare-base binary is empty: $COMPARE_BASE" >&2
        exit 1
    }
fi
for embedded_file in $EMBEDDED_STDLIB; do
    [ -f "$embedded_file" ] || {
        echo "embedded stdlib build-input declarations not found: $embedded_file" >&2
        exit 1
    }
done

SECTION_TOOL_CANDIDATES=
if command -v llvm-readobj >/dev/null 2>&1; then
    SECTION_TOOL_CANDIDATES="${SECTION_TOOL_CANDIDATES} llvm-readobj"
fi
if command -v readelf >/dev/null 2>&1; then
    SECTION_TOOL_CANDIDATES="${SECTION_TOOL_CANDIDATES} readelf"
fi
if command -v objdump >/dev/null 2>&1; then
    SECTION_TOOL_CANDIDATES="${SECTION_TOOL_CANDIDATES} objdump"
fi
if [ -z "$SECTION_TOOL_CANDIDATES" ]; then
    echo "no section reader found: install llvm-readobj, readelf, or objdump" >&2
    exit 1
fi

tmp_root=${TMPDIR:-${TEMP:-/tmp}}
mkdir -p "$tmp_root"
tmp_dir=$(mktemp -d "$tmp_root/tl-stage0-size.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM

parse_llvm_readobj_sections() {
    _tool=$1
    _bin=$2
    _out=$3
    "$_tool" --sections "$_bin" | LC_ALL=C awk -v out="$_out" '
function trim(value) {
    sub(/\r$/, "", value)
    sub(/^[ \t]+/, "", value)
    sub(/[ \t]+$/, "", value)
    return value
}

function decimal(value, s, i, c, digit, n) {
    value = trim(value)
    if (value ~ /^0[xX]/) {
        s = substr(value, 3)
        n = 0
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (c >= "0" && c <= "9") {
                digit = c + 0
            } else if (c >= "a" && c <= "f") {
                digit = index("abcdef", c) + 9
            } else if (c >= "A" && c <= "F") {
                digit = index("ABCDEF", c) + 9
            } else {
                digit = 0
            }
            n = (n * 16) + digit
        }
        return n
    }
    return value + 0
}

function value_after_colon(line, value) {
    value = line
    sub(/\r$/, "", value)
    sub(/^[^:]+:[ \t]*/, "", value)
    return trim(value)
}

function flush_section() {
    if (!in_section || name == "") {
        return
    }
    if (raw == "" && size != "") {
        raw = size
        if (type == "SHT_NOBITS") {
            raw = 0
        }
    }
    if (virtual == "" && size != "") {
        virtual = size
    }
    if (raw == "") {
        return
    }
    order += 1
    print order "\t" name "\t" raw "\t" (virtual == "" ? raw : virtual) >> out
}

{ sub(/\r$/, "") }

/^Format:/ {
    format = value_after_colon($0)
}

/^[ \t]*Section[ \t]*\{/ {
    name = ""
    type = ""
    raw = ""
    virtual = ""
    size = ""
    in_section = 1
    next
}

in_section && /^[ \t]*Name:/ {
    name = value_after_colon($0)
    sub(/[ \t]+\(.*$/, "", name)
    next
}

in_section && /^[ \t]*Type:/ {
    type = value_after_colon($0)
    sub(/[ \t(].*$/, "", type)
    next
}

in_section && /^[ \t]*RawDataSize:/ {
    raw = decimal(value_after_colon($0))
    next
}

in_section && /^[ \t]*VirtualSize:/ {
    virtual = decimal(value_after_colon($0))
    next
}

in_section && /^[ \t]*Size:/ {
    size = decimal(value_after_colon($0))
    next
}

in_section && /^[ \t]*\}/ {
    flush_section()
    in_section = 0
    next
}

END {
    if (format != "") {
        print format > (out ".format")
    }
}
'
}

parse_readelf_sections() {
    _tool=$1
    _bin=$2
    _out=$3
    "$_tool" -SW "$_bin" | LC_ALL=C awk -v out="$_out" '
function decimal_hex(value, s, i, c, digit, n) {
    s = value
    sub(/^0[xX]/, "", s)
    n = 0
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c >= "0" && c <= "9") {
            digit = c + 0
        } else if (c >= "a" && c <= "f") {
            digit = index("abcdef", c) + 9
        } else if (c >= "A" && c <= "F") {
            digit = index("ABCDEF", c) + 9
        } else {
            digit = 0
        }
        n = (n * 16) + digit
    }
    return n
}

{ sub(/\r$/, "") }

/^[ \t]*\[/ {
    if ($1 == "[") {
        name = $3
        type = $4
        size = decimal_hex($7)
    } else {
        name = $2
        type = $3
        size = decimal_hex($6)
    }
    if (name == "NULL" || name == "Name" || type == "Type") {
        next
    }
    order += 1
    raw = size
    if (type == "NOBITS") {
        raw = 0
    }
    print order "\t" name "\t" raw "\t" size >> out
}
'
    printf 'ELF (readelf)\n' > "$_out.format"
}

parse_objdump_sections() {
    _tool=$1
    _bin=$2
    _out=$3
    "$_tool" -h "$_bin" | LC_ALL=C awk -v out="$_out" '
function decimal_hex(value, s, i, c, digit, n) {
    s = value
    sub(/^0[xX]/, "", s)
    n = 0
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c >= "0" && c <= "9") {
            digit = c + 0
        } else if (c >= "a" && c <= "f") {
            digit = index("abcdef", c) + 9
        } else if (c >= "A" && c <= "F") {
            digit = index("ABCDEF", c) + 9
        } else {
            digit = 0
        }
        n = (n * 16) + digit
    }
    return n
}

{ sub(/\r$/, "") }

/^[ \t]*[0-9]+[ \t]+/ {
    order += 1
    size = decimal_hex($3)
    print order "\t" $2 "\t" size "\t" size >> out
}
'
    printf 'object file (objdump)\n' > "$_out.format"
}

parse_sections_with_tool() {
    _pswt_tool=$1
    _pswt_bin=$2
    _pswt_out=$3
    : > "$_pswt_out"
    rm -f "$_pswt_out.format"
    case "$_pswt_tool" in
        llvm-readobj) parse_llvm_readobj_sections "$_pswt_tool" "$_pswt_bin" "$_pswt_out" ;;
        readelf) parse_readelf_sections "$_pswt_tool" "$_pswt_bin" "$_pswt_out" ;;
        objdump) parse_objdump_sections "$_pswt_tool" "$_pswt_bin" "$_pswt_out" ;;
    esac
}

parse_sections_for_binary() {
    _psfb_bin=$1
    _psfb_out=$2
    _psfb_tag=$3
    PARSED_SECTION_TOOL=
    for _psfb_cand in $SECTION_TOOL_CANDIDATES; do
        _psfb_err="$tmp_dir/sections-$_psfb_tag-$_psfb_cand.err"
        if parse_sections_with_tool "$_psfb_cand" "$_psfb_bin" "$_psfb_out" 2> "$_psfb_err" \
                && [ -s "$_psfb_out" ]; then
            PARSED_SECTION_TOOL=$_psfb_cand
            return 0
        fi
    done
    echo "could not parse any sections from $_psfb_bin with available section readers" >&2
    for _psfb_cand in $SECTION_TOOL_CANDIDATES; do
        _psfb_err="$tmp_dir/sections-$_psfb_tag-$_psfb_cand.err"
        if [ -s "$_psfb_err" ]; then
            sed "s/^/  $_psfb_cand: /" "$_psfb_err" >&2
        fi
    done
    return 1
}

is_elf_binary() {
    _magic=$(LC_ALL=C od -An -tx1 -N4 "$1" 2>/dev/null | tr -d ' \t\r\n')
    [ "$_magic" = "7f454c46" ]
}

find_strip_tool() {
    if command -v strip >/dev/null 2>&1; then
        printf 'strip\n'
        return 0
    fi
    if command -v llvm-strip >/dev/null 2>&1; then
        printf 'llvm-strip\n'
        return 0
    fi
    return 1
}

prepare_measured_binary() {
    _pmb_in=$1
    _pmb_copy=$2
    if is_elf_binary "$_pmb_in"; then
        _pmb_strip=$(find_strip_tool) || {
            echo "stage0 size analyzer: ELF binary requires strip or llvm-strip: $_pmb_in" >&2
            return 1
        }
        cp -- "$_pmb_in" "$_pmb_copy"
        chmod u+w -- "$_pmb_copy" 2>/dev/null || true
        if ! "$_pmb_strip" "$_pmb_copy" > /dev/null 2> "$_pmb_copy.strip.err"; then
            echo "stage0 size analyzer: could not strip a copy of $_pmb_in using $_pmb_strip" >&2
            if [ -s "$_pmb_copy.strip.err" ]; then
                sed 's/^/  /' "$_pmb_copy.strip.err" >&2
            fi
            return 1
        fi
        MEASURED_BINARY_PATH=$_pmb_copy
        MEASURED_STRIPPED_APPLIED=yes
    else
        MEASURED_BINARY_PATH=$_pmb_in
        MEASURED_STRIPPED_APPLIED=no
    fi
    MEASURED_BINARY_BYTES=$(wc -c < "$MEASURED_BINARY_PATH" | tr -d ' \t\r\n')
}

count_compiler_source_lines() {
    for _src_file in $COMPILER_SOURCES; do
        [ -f "$_src_file" ] && printf '%s\n' "$_src_file"
    done | LC_ALL=C awk '
        {
            f = $0
            while ((getline line < f) > 0) {
                lines++
            }
            close(f)
        }
        END { printf "%d\n", lines + 0 }
    '
}

sections_tsv="$tmp_dir/sections.tsv"
parse_sections_for_binary "$BINARY" "$sections_tsv" candidate
SECTION_TOOL=$PARSED_SECTION_TOOL

printf 'binary\tok\t' > "$tmp_dir/scanner-results.tsv"
scan_stage0_payloads "$BINARY" both >> "$tmp_dir/scanner-results.tsv"
printf 'binary\t%s\t%s\n' "$EMBEDDED_STDLIB" "$COMPILER_SOURCES" > "$tmp_dir/case-list.tsv"
{
    for source in $EMBEDDED_STDLIB; do printf 'binary\tmanifest\t%s\n' "$source"; done
    for source in $COMPILER_SOURCES; do printf 'binary\tcompiler\t%s\n' "$source"; done
} > "$tmp_dir/source-list.tsv"
stage0_payload_reports "$tmp_dir/scanner-results.tsv" "$tmp_dir/source-list.tsv" \
    "$tmp_dir/case-list.tsv" "$tmp_dir"
IFS= read -r report_status < "$tmp_dir/binary.status"
if [ "$report_status" != 0 ]; then
    cat "$tmp_dir/binary.err" >&2
    exit 1
fi

format=$(cat "$sections_tsv.format" 2>/dev/null || printf 'unknown')
binary_bytes=$(wc -c < "$BINARY" | tr -d ' \t\r\n')
section_raw_total=$(LC_ALL=C awk -F '\t' '{ total += $3 } END { printf "%d\n", total }' "$sections_tsv")
section_virtual_total=$(LC_ALL=C awk -F '\t' '{ total += $4 } END { printf "%d\n", total }' "$sections_tsv")

delta_stripped_bytes=0
base_stripped_bytes=0
candidate_stripped_bytes=0

if [ -n "$COMPARE_BASE" ]; then
    base_total_bytes=$(wc -c < "$COMPARE_BASE" | tr -d ' \t\r\n')
    prepare_measured_binary "$COMPARE_BASE" "$tmp_dir/base-measured"
    base_measured_path=$MEASURED_BINARY_PATH
    base_stripped_applied=$MEASURED_STRIPPED_APPLIED
    base_stripped_bytes=$MEASURED_BINARY_BYTES

    prepare_measured_binary "$BINARY" "$tmp_dir/candidate-measured"
    cand_measured_path=$MEASURED_BINARY_PATH
    cand_stripped_applied=$MEASURED_STRIPPED_APPLIED
    candidate_stripped_bytes=$MEASURED_BINARY_BYTES

    base_sections_tsv="$tmp_dir/base-sections.tsv"
    parse_sections_for_binary "$base_measured_path" "$base_sections_tsv" base
    base_format=$(cat "$base_sections_tsv.format" 2>/dev/null || printf 'unknown')

    if [ "$cand_stripped_applied" = yes ]; then
        cand_delta_sections_tsv="$tmp_dir/cand-stripped-sections.tsv"
        parse_sections_for_binary "$cand_measured_path" "$cand_delta_sections_tsv" cand-stripped
    else
        cand_delta_sections_tsv=$sections_tsv
    fi

    delta_total_bytes=$((binary_bytes - base_total_bytes))
    delta_stripped_bytes=$((candidate_stripped_bytes - base_stripped_bytes))
    src_tl_lines=$(count_compiler_source_lines)
    candidate_text_bytes=$(LC_ALL=C awk -F '\t' '$2 == ".text" { total += $3 } END { printf "%d\n", total + 0 }' "$cand_delta_sections_tsv")
    bytes_per_src_line=$(LC_ALL=C awk -v b="$candidate_stripped_bytes" -v l="$src_tl_lines" 'BEGIN { printf "%.4f\n", (l > 0 ? b / l : 0) }')
    text_bytes_per_src_line=$(LC_ALL=C awk -v b="$candidate_text_bytes" -v l="$src_tl_lines" 'BEGIN { printf "%.4f\n", (l > 0 ? b / l : 0) }')

    LC_ALL=C awk -F '\t' '
        FNR == NR {
            base[$2] += $3 + 0
            seen[$2] = 1
            next
        }
        {
            cand[$2] += $3 + 0
            seen[$2] = 1
        }
        END {
            n = 0
            for (sec in seen) {
                b = base[sec] + 0
                c = cand[sec] + 0
                if (b == 0 && c == 0) continue
                d = c - b
                ad = (d < 0 ? -d : d)
                n++
                name[n] = sec
                bv[n] = b
                cv[n] = c
                dv[n] = d
                adv[n] = ad
            }
            for (i = 2; i <= n; i++) {
                s = name[i]; b = bv[i]; c = cv[i]; d = dv[i]; ad = adv[i]
                j = i - 1
                while (j > 0 && (adv[j] < ad || (adv[j] == ad && (cv[j] < c || (cv[j] == c && name[j] > s))))) {
                    name[j + 1] = name[j]; bv[j + 1] = bv[j]
                    cv[j + 1] = cv[j]; dv[j + 1] = dv[j]; adv[j + 1] = adv[j]
                    j--
                }
                name[j + 1] = s; bv[j + 1] = b; cv[j + 1] = c; dv[j + 1] = d; adv[j + 1] = ad
            }
            for (i = 1; i <= n; i++) {
                printf "%s\t%d\t%d\t%d\n", name[i], bv[i], cv[i], dv[i]
            }
        }
    ' "$base_sections_tsv" "$cand_delta_sections_tsv" > "$tmp_dir/delta-sections.tsv"
fi

echo "stage0_binary_size"
printf 'binary\t%s\n' "$BINARY"
printf 'format\t%s\n' "$format"
printf 'section_tool\t%s\n' "$SECTION_TOOL"
printf 'total_bytes\t%s\n' "$binary_bytes"
printf 'section_raw_total_bytes\t%s\n' "$section_raw_total"
printf 'section_virtual_total_bytes\t%s\n' "$section_virtual_total"

echo
echo "section_raw_sizes"
printf 'section\traw_bytes\tvirtual_bytes\n'
sort -n -t "$tab" -k1,1 "$sections_tsv" \
    | awk -F '\t' '{ printf "%s\t%s\t%s\n", $2, $3, $4 }'

if [ -n "$COMPARE_BASE" ]; then
    echo
    echo "stage0_size_delta"
    printf 'base_binary\t%s\n' "$COMPARE_BASE"
    printf 'candidate_binary\t%s\n' "$BINARY"
    printf 'base_format\t%s\n' "$base_format"
    printf 'candidate_format\t%s\n' "$format"
    printf 'base_stripped_applied\t%s\n' "$base_stripped_applied"
    printf 'candidate_stripped_applied\t%s\n' "$cand_stripped_applied"
    printf 'src_tl_lines\t%s\n' "$src_tl_lines"
    printf 'bytes_per_src_line\t%s\n' "$bytes_per_src_line"
    printf 'text_bytes_per_src_line\t%s\n' "$text_bytes_per_src_line"
    if [ -n "$MAX_DELTA_BYTES" ]; then
        printf 'max_delta_bytes\t%s\n' "$MAX_DELTA_BYTES"
    fi
    printf 'metric\tbase_bytes\tcandidate_bytes\tdelta_bytes\n'
    printf 'total_bytes\t%s\t%s\t%s\n' "$base_total_bytes" "$binary_bytes" "$delta_total_bytes"
    printf 'stripped_bytes\t%s\t%s\t%s\n' "$base_stripped_bytes" "$candidate_stripped_bytes" "$delta_stripped_bytes"
    printf 'section\tbase_bytes\tcandidate_bytes\tdelta_bytes\n'
    cat "$tmp_dir/delta-sections.tsv"
fi

echo
cat "$tmp_dir/binary.out"

if [ -n "$MAX_DELTA_BYTES" ] && [ "$delta_stripped_bytes" -gt "$MAX_DELTA_BYTES" ]; then
    excess=$((delta_stripped_bytes - MAX_DELTA_BYTES))
    echo "[stage0-size-delta] ERROR: stripped delta is ${delta_stripped_bytes} bytes (base=${base_stripped_bytes}, candidate=${candidate_stripped_bytes}), exceeding --max-delta-bytes ${MAX_DELTA_BYTES} by ${excess} bytes" >&2
    echo "[stage0-size-delta] top offending sections:" >&2
    LC_ALL=C awk -F '\t' '
        $4 + 0 > 0 {
            n++
            sec[n] = $1
            base[n] = $2 + 0
            cand[n] = $3 + 0
            delta[n] = $4 + 0
        }
        END {
            for (i = 2; i <= n; i++) {
                s = sec[i]; b = base[i]; c = cand[i]; d = delta[i]
                j = i - 1
                while (j > 0 && (delta[j] < d || (delta[j] == d && sec[j] > s))) {
                    sec[j + 1] = sec[j]; base[j + 1] = base[j]
                    cand[j + 1] = cand[j]; delta[j + 1] = delta[j]
                    j--
                }
                sec[j + 1] = s; base[j + 1] = b; cand[j + 1] = c; delta[j + 1] = d
            }
            limit = (n < 10 ? n : 10)
            if (limit == 0) {
                print "  (no growing sections; overhead outside section raw bytes)"
            } else {
                for (i = 1; i <= limit; i++) {
                    printf "  %s\tbase=%d\tcandidate=%d\tdelta=+%d\n", sec[i], base[i], cand[i], delta[i]
                }
            }
        }
    ' "$tmp_dir/delta-sections.tsv" >&2
    exit 1
fi
