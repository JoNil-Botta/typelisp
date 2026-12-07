#!/bin/sh
# Invoked by verify-static-pe-link.sh with a host oracle and COFF fixtures.
set -eu
TL=$1
RUN=$2
ORACLE="$RUN/oracle.exe"
. "$(dirname -- "$0")/lib-pe-debug-directory.sh"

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

# The rows of $1 (from llvm_rows) whose function the image kept: a primary
# contribution of projection $2. The PE linker's section GC may drop only a
# COMDAT function, so a missing function of object $3 outside a COMDAT fails.
kept_rows() {
    llvm-readobj --sections --symbols "$3" > "$RUN/cv-object.txt"
    awk -F '\t' '
        # Number each input by its argument position, so an empty input
        # (which reads no record) cannot shift the files after it.
        BEGIN { for (i = 1; i < ARGC; i++) position[ARGV[i]] = i }
        FILENAME != current { current = FILENAME; file = position[FILENAME] }
        file == 1 && $1 == "contribution" && $4 < 0 { kept[$14] = 1; next }
        file == 2 {
            split($0, f, " ")
            if (f[1] == "Number:") number = f[2]
            if ($0 ~ /IMAGE_SCN_LNK_COMDAT/) comdat[number] = 1
            if (f[1] == "Name:") name = f[2]
            if (f[1] == "Section:" && match($0, /\([0-9]+\)$/))
                home[name] = substr($0, RSTART + 1, RLENGTH - 2)
            next
        }
        file == 3 {
            if ($2 in kept) { print; next }
            if (!comdat[home[$2]]) {
                print "dropped non-COMDAT function " $2 > "/dev/stderr"
                bad = 1
            }
        }
        END { exit bad }
    ' "$2" "$RUN/cv-object.txt" "$1"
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

# Look up two independently selected physical owners using the PE alone.
# llvm-symbolizer must discover the adjacent PDB via its RSDS record.
check_pair() (
    name=$1
    projection=$2
    "$ORACLE" --check-pair pair/image.exe "pair/$name"
    llvm-readobj --coff-debug-directory pair/image.exe > pair/debug-entry
    llvm-pdbutil dump -summary "pair/$name" > pair/summary
    guid=$(awk '$1 == "GUID:" {print toupper($2)}' pair/summary)
    test -n "$guid"
    image_guid=$(pe_debug_guid pair/debug-entry) || { cat pair/debug-entry >&2; return 1; }
    [ "$image_guid" = "$guid" ] || { echo "image GUID $image_guid, $name GUID $guid" >&2; return 1; }
    grep -F "PDBFileName: $name" pair/debug-entry >/dev/null
    grep -F 'PDBAge: 1' pair/debug-entry >/dev/null
    check_pdb "pair/$name" "$projection"
    set -- $(section pair/image.exe '.text')
    awk -F '\t' -v seg="$1" -v text="$(($5))" '
        $1 == "file" {path[$2] = $3}
        $1 == "contribution" && $11 == seg {base[$2] = $12; name[$2] = $14}
        $1 == "line" && (path[$3] == "fixture/probe.tl" || path[$3] == "dep/src/lib.tl") && !seen[path[$3]]++ {
            printf "0x%x %s %s:%d:%d\n", text + base[$2] + $5, name[$2], path[$3], $7, $11
        }
    ' "$projection" > pair/lookups
    test "$(wc -l < pair/lookups)" -eq 2
    while read -r address symbol location; do
        (cd pair && llvm-symbolizer --relative-address --obj=image.exe "$address") > pair/location
        grep -Fx "$symbol" pair/location >/dev/null
        grep -Fx "$location" pair/location >/dev/null
    done < pair/lookups
)

command -v llvm-symbolizer >/dev/null 2>&1 || {
    echo 'Win64 PE/PDB address verification requires llvm-symbolizer.' >&2
    exit 127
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
"$ORACLE" --rsds "$RUN/root.obj" "$RUN/empty-pair" empty.pdb "$RUN/comdat.lib" > "$RUN/empty-pair.tsv"
test ! -s "$RUN/empty-pair.tsv"
"$ORACLE" --check-pair "$RUN/empty-pair/image.exe" "$RUN/empty-pair/empty.pdb"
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
            (
                mkdir "rsds-$opt"
                cd "rsds-$opt"
                "$ORACLE" --rsds "../probe-$opt.obj" pair "probe-$opt.pdb" "../$lib" > projection
                check_pair "probe-$opt.pdb" projection
                cmp projection "../probe-$opt.tsv"
            )
            check_image_map "probe-$opt.exe" "probe-$opt.tsv"
            llvm_rows "probe-$opt.obj" primary > "probe-$opt.object"
            {
                kept_rows "probe-$opt.object" "probe-$opt.tsv" "probe-$opt.obj"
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
    for file in image.exe "probe-$opt.pdb"; do
        cmp "$RUN/cv-a/rsds-$opt/pair/$file" "$RUN/cv-b/rsds-$opt/pair/$file"
    done
done

# Exercise the exact rename boundary with files the shell can damage after
# writing. Force a mkdir retry for both possible staging prefixes.
"$TL" build tools/pe-static-oracle/pair_stage_checks.tl --no-prebuilt-stdlib \
    --stdlib-root src --stdlib-root stdlib -o "$RUN/stage-checks.exe"
mkdir "$RUN/collisions"
(cd "$RUN/collisions" && "$RUN/stage-checks.exe")
test -z "$(ls -A "$RUN/collisions")"

for name in NUL.pdb con.log.pdb 'PrN .pdb' AUX.pdb cOm1.pdb lPt9.pdb \
    COM¹.pdb lpt².pdb COM³.pdb 'a<b.pdb' 'a>b.pdb' 'a"b.pdb' 'a|b.pdb' \
    'a?b.pdb' 'a*b.pdb' 'a:b.pdb' 'a/b.pdb' 'a\b.pdb' "$(printf 'a\037b.pdb')"; do
    if "$ORACLE" --rsds "$RUN/root.obj" "$RUN/bad-name" "$name" "$RUN/comdat.lib" 2> "$RUN/name.err"; then exit 1; fi
    grep -Fx 'expected a PDB basename' "$RUN/name.err" >/dev/null
    test ! -e "$RUN/bad-name"
done
for name in COM0.pdb COM10.pdb auxiliary.pdb .hidden.pdb; do
    "$ORACLE" --rsds "$RUN/root.obj" "$RUN/valid-$name" "$name" "$RUN/comdat.lib"
    "$ORACLE" --check-pair "$RUN/valid-$name/image.exe" "$RUN/valid-$name/$name"
done

# Corrupt serialized bytes selected using LLVM's independently decoded offsets.
(
    cd "$RUN/cv-a"
    pair=rsds-0/pair
    mkdir damaged
    cp "$pair/probe-0.pdb" damaged/
    record=$(awk '$1 == "PointerToRawData:" {print $2}' "$pair/debug-entry")
    record=$((record))
    flip() {
        old=$(od -An -tu1 -j "$2" -N1 "$1")
        printf '%b' "$(printf '\\%03o' "$((old ^ 1))")" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
    }
    reject_pair() {
        if "$ORACLE" --check-pair damaged/image.exe damaged/probe-0.pdb > damaged/out 2> damaged/error; then
            echo "Damaged pair accepted at $1" >&2
            exit 1
        fi
        grep -E 'invalid PE CodeView|PDB headers or age|content identity mismatch|section headers differ' damaged/error >/dev/null
    }
    pe=$(od -An -tu4 -j60 -N4 "$pair/image.exe")
    slot=$((pe + 24 + 112 + 6*8))
    # Slot RVA/size, entry type/size/RVA/file pointer, RSDS magic/GUID/age/name/NUL.
    for at in "$slot" "$((slot+4))" "$((record-16))" "$((record-12))" "$((record-8))" "$((record-4))" \
        "$record" "$((record+4))" "$((record+20))" "$((record+24))" "$((record+35))"; do
        cp "$pair/image.exe" damaged/image.exe
        flip damaged/image.exe "$at"
        reject_pair "$at"
    done
    # A matching pointer into file padding or beyond the image cannot own
    # either wire record, even when the slot itself still fits in the header.
    cp "$pair/image.exe" damaged/image.exe
    printf '\377\377\377\377' | dd of=damaged/image.exe bs=1 seek="$slot" conv=notrunc 2>/dev/null
    reject_pair "out-of-range directory RVA"
    cp "$pair/image.exe" damaged/image.exe
    llvm-pdbutil dump -streams -stream-blocks "$pair/probe-0.pdb" > damaged/streams
    for field in 1:4 1:8 1:12 3:8 6:0 10:4; do
        page=$(awk -v idx="${field%:*}" '$1=="Stream" {hit=($2==idx)} hit && $1=="Blocks:" {gsub(/[^0-9]/,"",$2);print $2;exit}' damaged/streams)
        cp "$pair/probe-0.pdb" damaged/probe-0.pdb
        at=$((4096*page + ${field#*:}))
        flip damaged/probe-0.pdb "$at"
        reject_pair "$field"
    done
    reject_stage() {
        # The unchanged content identity still agrees. Byte fidelity is the
        # only reason publication should fail, even to a fresh destination.
        "$ORACLE" --check-pair damaged/image.exe damaged/probe-0.pdb
        for dest in new-generation "$pair"; do
            if "$RUN/stage-checks.exe" "$pair/image.exe" "$pair/probe-0.pdb" damaged "$dest" 2> damaged/error; then exit 1; fi
            grep -Fx "staged $1 bytes differ" damaged/error
        done
        test ! -e new-generation
        cmp "$pair/image.exe" "$RUN/cv-b/rsds-0/pair/image.exe"
        cmp "$pair/probe-0.pdb" "$RUN/cv-b/rsds-0/pair/probe-0.pdb"
    }
    cp "$pair/probe-0.pdb" damaged/probe-0.pdb
    set -- $(section damaged/image.exe '.text')
    flip damaged/image.exe "$(($2))"
    reject_stage PE
    cp "$pair/image.exe" damaged/image.exe
    page=$(awk '$1=="Stream" {hit=($2==1)} hit && $1=="Blocks:" {gsub(/[^0-9]/,"",$2);print $2;exit}' damaged/streams)
    name_at=$((4096*page + 32))
    test "$(dd if=damaged/probe-0.pdb bs=1 skip="$name_at" count=6 2>/dev/null)" = /names
    printf /games | dd of=damaged/probe-0.pdb bs=1 seek="$name_at" conv=notrunc 2>/dev/null
    reject_stage PDB
    # Attempt to publish a different, valid pair over this generation.
    if "$ORACLE" --rsds probe-2.obj "$pair" probe-0.pdb dep/target/release/pe_cv_dep.lib > damaged/out 2> damaged/error; then exit 1; fi
    test -s damaged/error
    cmp "$pair/image.exe" "$RUN/cv-b/rsds-0/pair/image.exe"
    cmp "$pair/probe-0.pdb" "$RUN/cv-b/rsds-0/pair/probe-0.pdb"
    test -z "$(find rsds-0 -maxdepth 1 -name 'pe-oracle*' -print)"
)

# Corrupt individual fields of the known synthetic stream. All writes are
# within the fixture; the diagnostics must identify the exact rejected field.
set -- $(section "$RUN/cv-root.obj" '.debug$S')
cv_section=$1
cv_raw=$(($2))
cv_reloc=$(($3))
line=$((cv_raw + 68))
# Two well-formed PDBs with identical PE layout, basename and age. Change
# just the prevailing owner's first source line, then cross the pair.
cp "$RUN/cv-root.obj" "$RUN/cv-other-line.obj"
printf '\027' | dd of="$RUN/cv-other-line.obj" bs=1 seek="$((line+28))" conv=notrunc 2>/dev/null
"$ORACLE" --rsds "$RUN/cv-root.obj" "$RUN/cv-pair" cv.pdb "$RUN/cv-comdat.lib" > "$RUN/paired.tsv"
"$ORACLE" --rsds "$RUN/cv-other-line.obj" "$RUN/other-pair" cv.pdb "$RUN/cv-comdat.lib" > "$RUN/other.tsv"
if "$ORACLE" --check-pair "$RUN/cv-pair/image.exe" "$RUN/other-pair/cv.pdb" 2> "$RUN/crossed.log"; then exit 1; fi
grep -Fx 'PE/PDB content identity mismatch' "$RUN/crossed.log"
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
if "$ORACLE" --rsds "$RUN/cv-damaged.obj" "$RUN/cv-a/rsds-0/pair" probe-0.pdb "$RUN/cv-comdat.lib" \
    > "$RUN/bad-pair.tsv" 2> "$RUN/bad-pair.log"; then exit 1; fi
cmp "$RUN/cv-damaged.log" "$RUN/bad-pair.log"
cmp "$RUN/cv-a/rsds-0/pair/image.exe" "$RUN/cv-b/rsds-0/pair/image.exe"
cmp "$RUN/cv-a/rsds-0/pair/probe-0.pdb" "$RUN/cv-b/rsds-0/pair/probe-0.pdb"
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
# Past the PDB writer's old internal limits: 70,000 publics in 5.9 MB of
# records, and 1,120,000 C13 rows in 70,000 contributions with 140,000
# relocations. Function i spans 16 bytes, one row per byte, at line 16i+r+1.
awk -v count=70000 '
BEGIN {
    prefix = "scale_public_record_padded_beyond_the_old_four_mebibyte_budget_"
    print ".text"
    for (i = 0; i < count; ++i)
        printf ".globl %s%05d\n%s%05d:\n.fill 15,1,0x90\nret\n", prefix, i, prefix, i
    print ".globl _tl_start\n_tl_start: ret"
    print ".section .debug$S,\"dr\"\n.long 4\n.long 0xf3, 10\n.asciz \"\", \"scale.tl\"\n.p2align 2"
    print ".long 0xf4, 8, 1, 0"
    for (i = 0; i < count; ++i) {
        printf ".long 0xf2, 152\n.secrel32 %s%05d\n.secidx %s%05d\n.short 0\n.long 16, 0, 16, 140", prefix, i, prefix, i
        for (r = 0; r < 16; ++r)
            printf ", %d, %d", r, 2147483648 + 16 * i + r + 1
        printf "\n"
    }
}' > "$RUN/scale.s"
clang --target=x86_64-pc-windows-msvc -c "$RUN/scale.s" -o "$RUN/scale.obj"
# The projection prints one row per write. A pipe keeps that cheap, and a
# failed link prints no rows.
rows=$("$ORACLE" --rsds "$RUN/scale.obj" "$RUN/scale" scale.pdb | grep -c '^line')
test "$rows" -eq 1120000
"$ORACLE" --check-pair "$RUN/scale/image.exe" "$RUN/scale/scale.pdb"
llvm-pdbutil dump -summary -modules -publics "$RUN/scale/scale.pdb" > "$RUN/scale.dump" 2> "$RUN/scale.stderr"
if [ -s "$RUN/scale.stderr" ]; then
    cat "$RUN/scale.stderr" >&2
    exit 1
fi
test "$(grep -c 'S_PUB32' "$RUN/scale.dump")" -eq 70001
set -- $(section "$RUN/scale/image.exe" '.text')
text=$(($5))
for i in 0 65535 69999; do
    name=$(printf 'scale_public_record_padded_beyond_the_old_four_mebibyte_budget_%05d' "$i")
    (cd "$RUN/scale" && llvm-symbolizer --relative-address --obj=image.exe "$(printf '0x%x' $((text + 16 * i + 15)))") > "$RUN/scale.location"
    grep -Fx "$name" "$RUN/scale.location" >/dev/null
    grep -Fx "scale.tl:$((16 * i + 16)):0" "$RUN/scale.location" >/dev/null || { cat "$RUN/scale.location" >&2; exit 1; }
done
echo 'Static PE CodeView lines match LLVM, the selected image map, and remapped builds.'
echo 'Private PE PDB streams, publics, and C13 lines match LLVM and remapped builds.'

echo 'RSDS identity, placement, PE-only address lookup, mutation rejection and preserved pairs passed.'
