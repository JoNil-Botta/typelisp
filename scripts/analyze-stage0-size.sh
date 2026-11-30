#!/usr/bin/env sh
set -eu

# analyze-stage0-size.sh - linked stage0 binary size and embedded stdlib report.
#
# This reports file bytes, linked section raw sizes, and compressed/expanded
# compiler-owned payload bytes. It is a measurement helper, not a size budget
# gate.

usage() {
    cat >&2 <<'EOF'
usage: scripts/analyze-stage0-size.sh [options] <stage0-binary>

Options:
  --embedded-stdlib <file>  payload build-input declaration file to count
                            (default: the embedded stdlib payload module)
  --compiler-sources <files>  other compiler source files to inventory
                              (default: all top-level src/*.tl modules)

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
tmp_dir=$(mktemp -d "$tmp_root/tl-stage0-size.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM

sections_tsv="$tmp_dir/sections.tsv"

parse_llvm_readobj_sections() {
    "$SECTION_TOOL" --sections "$BINARY" | awk -v out="$sections_tsv" '
function trim(value) {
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
    "$SECTION_TOOL" -SW "$BINARY" | awk -v out="$sections_tsv" '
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
    printf 'ELF (readelf)\n' > "$sections_tsv.format"
}

parse_objdump_sections() {
    "$SECTION_TOOL" -h "$BINARY" | awk -v out="$sections_tsv" '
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

/^[ \t]*[0-9]+[ \t]+/ {
    order += 1
    size = decimal_hex($3)
    print order "\t" $2 "\t" size "\t" size >> out
}
'
    printf 'object file (objdump)\n' > "$sections_tsv.format"
}

parse_sections_with_tool() {
    SECTION_TOOL=$1
    : > "$sections_tsv"
    rm -f "$sections_tsv.format"
    case "$SECTION_TOOL" in
        llvm-readobj) parse_llvm_readobj_sections ;;
        readelf) parse_readelf_sections ;;
        objdump) parse_objdump_sections ;;
    esac
}

SECTION_TOOL=
for candidate in $SECTION_TOOL_CANDIDATES; do
    err_file="$tmp_dir/sections-$candidate.err"
    if parse_sections_with_tool "$candidate" 2> "$err_file" && [ -s "$sections_tsv" ]; then
        SECTION_TOOL=$candidate
        break
    fi
done

[ -n "$SECTION_TOOL" ] || {
    echo "could not parse any sections from $BINARY with available section readers" >&2
    for candidate in $SECTION_TOOL_CANDIDATES; do
        err_file="$tmp_dir/sections-$candidate.err"
        if [ -s "$err_file" ]; then
            sed "s/^/  $candidate: /" "$err_file" >&2
        fi
    done
    exit 1
}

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
binary_bytes=$(wc -c < "$BINARY" | tr -d ' ')
section_raw_total=$(awk -F '\t' '{ total += $3 } END { printf "%d\n", total }' "$sections_tsv")
section_virtual_total=$(awk -F '\t' '{ total += $4 } END { printf "%d\n", total }' "$sections_tsv")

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

echo
cat "$tmp_dir/binary.out"
