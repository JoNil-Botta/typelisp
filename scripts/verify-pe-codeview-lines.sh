#!/bin/sh
# Invoked by verify-static-pe-link.sh with a host oracle and COFF fixtures.
set -eu
TL=$1
RUN=$2
ORACLE="$RUN/oracle.exe"

# Translate LLVM's C13 rows to the same fields as the projection. End PCs use
# the next row of the contribution, including across file blocks.
llvm_rows() {
    llvm-readobj --codeview "$1" > "$RUN/cv-llvm.txt"
    awk -v module="$2" -v only="${3:-}" '
    function hex(s,  n,i) {
        s = tolower(substr(s, 3))
        for (i = 1; i <= length(s); ++i)
            n = 16 * n + index("0123456789abcdef", substr(s, i, 1)) - 1
        return n + 0
    }
    function flush(end) {
        if (row && (!only || name == only))
            print module, name, size, offset, path, pc, end, line, line + delta, stmt, columns, col, colend
        row = 0
    }
    BEGIN { OFS = "\t" }
    /FunctionLineTable \[/ { flush(size); active = 1 }
    !active { next }
    $1 == "LinkageName:" { name = $2 }
    $1 == "Flags:" { columns = hex($2) }
    $1 == "CodeSize:" { size = hex($2) }
    $1 == "Filename:" {
        path_pending = $0
        sub(/^[[:space:]]*Filename: /, "", path_pending)
        sub(/[[:space:]]*$/, "", path_pending)
        offset_pending = hex(substr($NF, 2, length($NF) - 2))
        sub(/ \(0x[[:xdigit:]]+\)$/, "", path_pending)
    }
    $1 ~ /^\+0x[[:xdigit:]]+$/ {
        new_pc = hex(substr($1, 2))
        flush(new_pc)
        pc = new_pc; offset = offset_pending; path = path_pending
        col = colend = 0; row = 1
    }
    $1 == "LineNumberStart:" { line = $2 + 0 }
    $1 == "LineNumberEndDelta:" { delta = $2 + 0 }
    $1 == "IsStatement:" { stmt = ($2 == "Yes") ? 1 : 0 }
    $1 == "ColStart:" { col = $2 + 0 }
    $1 == "ColEnd:" { colend = $2 + 0 }
    END { flush(size) }
    ' "$RUN/cv-llvm.txt"
}

projected_rows() {
    awk -F '\t' '
    BEGIN { OFS = "\t" }
    $1 == "file" { path[$2] = $3 }
    $1 == "contribution" { module[$2] = ($4 < 0) ? "primary" : "member"; name[$2] = $14; size[$2] = $13 }
    $1 == "line" { print module[$2], name[$2], size[$2], $4, path[$3], $5, $6, $7, $8, $9, $10, $11, $12 }
    ' "$1"
}

# LLVM's YAML view exposes the C13 fields (including columns and end-line
# delta) that its human-readable line dump omits.
check_pdb() {
    pdb=$1
    projection=$2
    llvm-pdbutil dump -summary -streams -stream-blocks -named-streams -string-table \
        -modules -section-contribs -section-map -section-headers -types -ids \
        -files -publics -public-extras -l "$pdb" > "$pdb.dump" 2> "$pdb.stderr"
    if [ -s "$pdb.stderr" ]; then
        cat "$pdb.stderr" >&2
        return 1
    fi
    grep -E 'Stream +0 +\( +0 bytes\)' "$pdb.dump" >/dev/null
    grep -E 'Stream +7 +\(4294967295 bytes\)' "$pdb.dump" >/dev/null
    grep -F 'Has Publics: true' "$pdb.dump" >/dev/null
    grep -F '/names' "$pdb.dump" >/dev/null
    test "$(grep -c 'Showing 0 records' "$pdb.dump")" -eq 2
    llvm-pdbutil pdb2yaml --dbi-stream --modules --subsections=lines --subsections=fc \
        "$pdb" > "$pdb.yaml"
    awk '
        function flush( i) {
            for (i = 1; i <= rows; ++i)
                print mod, file, seg, base, size, pc[i], line[i], delta[i], stmt[i], columns,
                    columns ? low[i] : 0, columns ? high[i] : 0
            rows = cols = 0
        }
        BEGIN { OFS = "\t" }
        $2 == "Module:" { flush(); mod = $3 }
        $2 == "!Lines" { flush(); active = 1 }
        $2 == "!FileChecksums" { flush(); active = 0 }
        !active { next }
        $1 == "CodeSize:" { size = $2 }
        $1 == "Flags:" { columns = ($0 ~ /HasColumnInfo/) ? 1 : 0 }
        $1 == "RelocOffset:" { base = $2 }
        $1 == "RelocSegment:" { seg = $2 }
        $2 == "FileName:" { flush(); file = $3; gsub(/^["\047]|["\047]$/, "", file) }
        $2 == "Offset:" { pc[++rows] = $3 }
        $1 == "LineStart:" { line[rows] = $2 }
        $1 == "EndDelta:" { delta[rows] = $2 }
        $1 == "IsStatement:" { stmt[rows] = ($2 == "true") ? 1 : 0 }
        $2 == "StartColumn:" { low[++cols] = $3 }
        $1 == "EndColumn:" { high[cols] = $2 }
        END { flush() }
    ' "$pdb.yaml" > "$pdb.rows"
    awk -F '\t' '
        BEGIN { OFS = "\t" }
        $1 == "file" { path[$2] = $3 }
        $1 == "contribution" {
            mod[$2] = ($4 < 0) ? "primary.obj" : "archive-" $3 "-member-" $4 ".obj"
            seg[$2] = $11; base[$2] = $12; size[$2] = $13
        }
        $1 == "line" {
            print mod[$2], path[$3], seg[$2], base[$2], size[$2], $5, $7, $8 - $7, $9, $10, $11, $12
        }
    ' "$projection" > "$pdb.expected"
    diff -u "$pdb.expected" "$pdb.rows"
}

section() {
    llvm-readobj --sections "$1" > "$RUN/cv-sections.txt"
    awk -v name="$2" '
        $1 == "Number:" { number = $2 }
        $1 == "Name:" { selected = ($2 == name) }
        selected && $1 == "VirtualSize:" { virtual = $2 }
        selected && $1 == "VirtualAddress:" { rva = $2 }
        selected && $1 == "RawDataSize:" { size = $2 }
        selected && $1 == "PointerToRawData:" { raw = $2 }
        selected && $1 == "PointerToRelocations:" { rel = $2 }
        selected && $1 == "}" { print number, raw, rel, size, rva, virtual; found = 1; exit }
        END { if (!found) exit 1 }
    ' "$RUN/cv-sections.txt"
}

# Assert extents in the actual PE section table, then check exact placement
# for two known physical owners below.
check_image_map() {
    image=$1
    dump=$2
    set -- $(section "$image" '.text')
    awk -F '\t' -v section="$1" -v extent="$(($6))" '
        $1 == "contribution" {
            if ($11 != section || $12 < 0 || $12 + $13 > extent) exit 1
            if ($12 > 0) placed = 1
        }
        END { if (!placed) exit 1 }
    ' "$dump"
}

command -v llvm-pdbutil >/dev/null 2>&1 || {
    echo 'Win64 PDB verification requires llvm-pdbutil.' >&2
    exit 127
}
"$ORACLE" --msf-checks
"$ORACLE" --pdb "$RUN/cv-root.obj" "$RUN/cv.exe" "$RUN/cv.pdb" "$RUN/cv-comdat.lib" > "$RUN/cv.tsv"
check_pdb "$RUN/cv.pdb" "$RUN/cv.tsv"
"$ORACLE" --pdb "$RUN/root.obj" "$RUN/empty-pdb.exe" "$RUN/empty.pdb" "$RUN/comdat.lib" > "$RUN/empty-pdb.tsv"
cmp "$RUN/comdat.exe" "$RUN/empty-pdb.exe"
test ! -s "$RUN/empty-pdb.tsv"
check_pdb "$RUN/empty.pdb" "$RUN/empty-pdb.tsv"
cmp "$RUN/comdat.exe" "$RUN/cv.exe"
{
    llvm_rows "$RUN/cv-root.obj" primary choose
    llvm_rows "$RUN/cv-member.obj" member archive_value
} > "$RUN/cv.expected"
projected_rows "$RUN/cv.tsv" > "$RUN/cv.actual"
diff -u "$RUN/cv.expected" "$RUN/cv.actual"
check_image_map "$RUN/cv.exe" "$RUN/cv.tsv"

# Read the public address order through LLVM's hash and address maps.
awk '
    $3 == "S_PUB32" { record = $1; name = $NF; gsub(/`/, "", name); names[record] = name }
    $1 == "flags" { split($NF, addr, ":"); addresses[record] = addr[1] + 0 "\t" addr[2] + 0 }
    /Hash Entries/ { mode = 1; next }
    /Hash Buckets/ { mode = 0; next }
    /Address Map/ { mode = 2; next }
    $1 == "off" && mode == 1 { hashed[$3 - 1] = 1 }
    $1 == "off" && mode == 2 {
        if (!($3 in names) || !($3 in hashed) || seen[$3]++) exit 1
        print names[$3] "\t" addresses[$3]
    }
' "$RUN/cv.pdb.dump" > "$RUN/cv.publics"
awk -F '	' '
    BEGIN { OFS = "	" }
    $1 == "contribution" { print $14, $11, $12 }
' "$RUN/cv.tsv" | sort > "$RUN/cv.publics.expected"
awk -F '	' '$1 == "archive_value" || $1 == "choose"' "$RUN/cv.publics" | sort > "$RUN/cv.publics.actual"
diff -u "$RUN/cv.publics.expected" "$RUN/cv.publics.actual"
test "$(cut -f 1 "$RUN/cv.publics" | paste -sd ' ' -)" = '_tl_start archive_value choose shared_slot'

set -- $(section "$RUN/cv-root.obj" '.text')
root_size=$4
set -- $(section "$RUN/cv-member.obj" '.text')
member_raw=$2
member_size=$4
# Four-byte member alignment, followed immediately by the prevailing COMDAT.
member_offset=$(((root_size + 3) / 4 * 4))
choose_offset=$((member_offset + member_size))
set -- $(section "$RUN/cv-root.obj" '.text$choose')
choose_section=$1
choose_raw=$2
choose_size=$4
set -- $(section "$RUN/cv.exe" '.text')
image_raw=$2
awk -F '\t' -v choose="$choose_offset" -v member="$member_offset" '
    $1 == "contribution" && $14 == "choose" && $4 == -1 && $12 == choose { ++seen }
    $1 == "contribution" && $14 == "archive_value" && $4 >= 0 && $12 == member { ++seen }
    END { exit seen != 2 }
' "$RUN/cv.tsv"
dd if="$RUN/cv-root.obj" bs=1 skip="$((choose_raw))" count="$choose_size" of="$RUN/cv.owner" 2>/dev/null
dd if="$RUN/cv.exe" bs=1 skip="$((image_raw + choose_offset))" count="$choose_size" of="$RUN/cv.mapped" 2>/dev/null
cmp "$RUN/cv.owner" "$RUN/cv.mapped"
# Start after the archive owner's RIP-relative LEA, the sole applied fixup.
dd if="$RUN/cv-member.obj" bs=1 skip="$((member_raw + 7))" count="$((member_size - 7))" of="$RUN/cv.owner" 2>/dev/null
dd if="$RUN/cv.exe" bs=1 skip="$((image_raw + member_offset + 7))" count="$((member_size - 7))" of="$RUN/cv.mapped" 2>/dev/null
cmp "$RUN/cv.owner" "$RUN/cv.mapped"

# A real package library contributes compiler-emitted CodeView in both
# profiles. Link from batch-generated debug source objects so this check
# never depends on public package PDB staging or a host linker.
for tree in a b; do
    (
        mkdir -p "$RUN/cv-$tree/dep/src"
        cd "$RUN/cv-$tree"
        # Batch filenames are read by TypeLisp without shell path conversion.
        source_root=$PWD
        if command -v cygpath >/dev/null 2>&1; then
            source_root=$(cygpath -am "$PWD")
        fi
        export TYPELISP_REMAP_PATH_PREFIX="$source_root=fixture"
        cat > dep/typelisp.pkg <<'PKG'
(package (name "pe_cv_dep") (version "0.1.0") (kind "lib") (entry "src/lib.tl"))
PKG
        printf '%s\n' '(define (answer [x : i64]) : i64 (+ x 1))' > dep/src/lib.tl
        cat > probe.tl <<'SRC'
(extern (answer [x : i64]) : i64 (:symbol "_tl___tl_package_pe_5fcv_5fdep_2fsrc_2flib_2etl_3a_3aanswer"))
(define (helper [x : i64]) : i64 (+ x 1))
(define (main) : i64 (answer (helper 40)))
SRC
        for opt in 0 2; do
            case "$opt" in 0) profile=dev;; 2) profile=release;; esac
            "$TL" build --manifest-path dep/typelisp.pkg --profile "$profile" \
                --target windows-x86_64 --no-prebuilt-stdlib -g
            lib="dep/target/$profile/pe_cv_dep.lib"
            printf '%s|%s|%s\n' "$source_root/probe.tl" "probe-$opt.obj" "probe-$opt.s" > jobs
            "$TL" compile --batch jobs --windows-coff-plan plan --target windows-x86_64 \
                --no-prebuilt-stdlib --opt-level "$opt" -g
            "$ORACLE" --pdb "probe-$opt.obj" "probe-$opt.exe" "probe-$opt.pdb" "$lib" > "probe-$opt.tsv"
            check_pdb "probe-$opt.pdb" "probe-$opt.tsv"
            "$ORACLE" "probe-$opt.obj" "plain-$opt.exe" "$lib"
            cmp "probe-$opt.exe" "plain-$opt.exe"
            check_image_map "probe-$opt.exe" "probe-$opt.tsv"
            {
                llvm_rows "probe-$opt.obj" primary
                llvm_rows "$lib" member
            } > "probe-$opt.expected"
            projected_rows "probe-$opt.tsv" > "probe-$opt.actual"
            diff -u "probe-$opt.expected" "probe-$opt.actual"
            grep -F 'fixture/probe.tl' "probe-$opt.actual" >/dev/null
        done
    )
done
for opt in 0 2; do
    cmp "$RUN/cv-a/probe-$opt.tsv" "$RUN/cv-b/probe-$opt.tsv"
    cmp "$RUN/cv-a/probe-$opt.exe" "$RUN/cv-b/probe-$opt.exe"
    cmp "$RUN/cv-a/probe-$opt.pdb" "$RUN/cv-b/probe-$opt.pdb"
done

# Corrupt individual fields of the known synthetic stream. All writes are
# within the fixture; the diagnostics must identify the exact rejected field.
set -- $(section "$RUN/cv-root.obj" '.debug$S')
cv_section=$1
cv_raw=$(($2))
cv_reloc=$(($3))
line=$((cv_raw + 68))
reject() {
    cp "$RUN/cv-root.obj" "$RUN/cv-damaged.obj"
    printf '%b' "$2" | dd of="$RUN/cv-damaged.obj" bs=1 seek="$1" conv=notrunc 2>/dev/null
    if "$ORACLE" --codeview-lines "$RUN/cv-damaged.obj" "$RUN/cv.exe" "$RUN/cv-comdat.lib" \
        > "$RUN/cv-damaged.tsv" 2> "$RUN/cv-damaged.log"; then
        echo "CodeView mutation at $1 accepted" >&2
        exit 1
    fi
    grep -Fx "CodeView primary object section $cv_section object byte $3: $4" "$RUN/cv-damaged.log"
    test ! -s "$RUN/cv-damaged.tsv"
    cmp "$RUN/comdat.exe" "$RUN/cv.exe"
}
reject "$cv_raw" '\000' "$cv_raw" 'expected C13 signature'
if "$ORACLE" --pdb "$RUN/cv-damaged.obj" "$RUN/bad-pdb.exe" "$RUN/bad.pdb" "$RUN/cv-comdat.lib" \
    > "$RUN/bad-pdb.tsv" 2> "$RUN/bad-pdb.log"; then
    echo 'Malformed CodeView reached the PDB writer.' >&2
    exit 1
fi
cmp "$RUN/cv-damaged.log" "$RUN/bad-pdb.log"
test ! -e "$RUN/bad.pdb"
test ! -e "$RUN/bad-pdb.exe"
"$ORACLE" "$RUN/cv-damaged.obj" "$RUN/cv-release.exe" "$RUN/cv-comdat.lib"
cmp "$RUN/comdat.exe" "$RUN/cv-release.exe"
reject "$((cv_raw + 8))" '\377\377\377\377' "$((cv_raw + 8))" 'C13 subsection extent or alignment'
reject "$((cv_raw + 34))" '\001' "$((cv_raw + 34))" 'nonzero C13 subsection padding'
reject "$((cv_raw + 44))" '\002' "$((cv_raw + 44))" 'invalid C13 filename offset'
reject "$((cv_raw + 48))" '\001' "$((cv_raw + 48))" 'expected C13 checksum kind none'
reject "$line" '\001' "$line" 'nonzero C13 SECREL addend'
reject "$((line + 4))" '\001' "$((line + 4))" 'nonzero C13 SECTION addend'
reject "$((line + 6))" '\002' "$((line + 6))" 'unsupported C13 line flags'
reject "$((line + 8))" '\377' "$((line + 8))" "C13 contribution from 0 of size 255 exceeds physical owner $choose_section of size $choose_size"
reject "$((line + 12))" '\001' "$((line + 12))" 'invalid module-local C13 checksum offset'
reject "$((line + 16))" '\377\377\377\377' "$((line + 20))" 'invalid C13 file block extent'
reject "$((line + 24))" '\377' "$((line + 24))" 'invalid C13 row displacement'
reject "$((cv_reloc + 8))" '\003' "$line" 'expected C13 SECREL fixup'
reject "$((cv_reloc + 14))" '\000\000\000\000' "$((cv_reloc + 14))" 'C13 fixups name different physical symbols'
reject "$((cv_reloc + 4))" '\001\000\000\000' "$((cv_reloc + 4))" 'invalid AMD64 relocation'
reject "$((cv_reloc + 10))" '\004' "$((line + 4))" 'expected C13 SECTION fixup'

# The shared relocation validation accepts either physical order.
cp "$RUN/cv-root.obj" "$RUN/cv-reordered.obj"
dd if="$RUN/cv-root.obj" of="$RUN/cv-reordered.obj" bs=1 skip="$((cv_reloc + 10))" seek="$cv_reloc" count=10 conv=notrunc 2>/dev/null
dd if="$RUN/cv-root.obj" of="$RUN/cv-reordered.obj" bs=1 skip="$cv_reloc" seek="$((cv_reloc + 10))" count=10 conv=notrunc 2>/dev/null
"$ORACLE" --codeview-lines "$RUN/cv-reordered.obj" "$RUN/cv-reordered.exe" "$RUN/cv-comdat.lib" > "$RUN/cv-reordered.tsv"
cmp "$RUN/cv.tsv" "$RUN/cv-reordered.tsv"
cmp "$RUN/cv.exe" "$RUN/cv-reordered.exe"

# Corrupt the selected member in place so its physical identity is unchanged.
set -- $(section "$RUN/cv-member.obj" '.debug$S')
member_section=$1
member_debug=$(($2))
set -- $(awk -F '\t' '$1 == "contribution" && $14 == "archive_value" {print $4, $5, $7}' "$RUN/cv.tsv")
member_ordinal=$1
member_header=$2
member_line=$3
reject_member() {
    archive_byte=$((member_header + 60 + $1))
    cp "$RUN/cv-comdat.lib" "$RUN/cv-damaged.lib"
    printf '%b' "$2" | dd of="$RUN/cv-damaged.lib" bs=1 seek="$archive_byte" conv=notrunc 2>/dev/null
    if "$ORACLE" --codeview-lines "$RUN/cv-root.obj" "$RUN/cv.exe" "$RUN/cv-damaged.lib" \
        > "$RUN/cv-damaged.tsv" 2> "$RUN/cv-damaged.log"; then
        exit 1
    fi
    grep -Fx "CodeView archive 0 member $member_ordinal (header byte $member_header, archive byte $archive_byte) section $member_section object byte $1: $3" "$RUN/cv-damaged.log"
    test ! -s "$RUN/cv-damaged.tsv"
    cmp "$RUN/comdat.exe" "$RUN/cv.exe"
}
reject_member "$member_debug" '\000' 'expected C13 signature'
reject_member "$((member_line + 34))" '\001' 'invalid C13 column range'
echo 'Static PE CodeView lines match LLVM, the selected image map, and remapped builds.'
echo 'Private PE PDB streams, publics, and C13 lines match LLVM and remapped builds.'
