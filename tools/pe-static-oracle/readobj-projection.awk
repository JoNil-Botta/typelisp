# Project `llvm-readobj --sections --relocations --symbols` of one COFF or
# bigobj object onto the S/R/Y/A lines of linker_coff_object_reader_test_dump
# `shape`. Section relocation counts are the rows llvm-readobj lists, so an
# overflowed section reports its real count rather than the 0xffff marker.
function hex(s,    i, c, v) {
    sub(/^0x/, "", s)
    v = 0
    for (i = 1; i <= length(s); i++) {
        c = index("0123456789abcdef", tolower(substr(s, i, 1))) - 1
        v = v * 16 + c
    }
    return v
}
# The value inside the last "(...)" of the line.
function paren(line,    s) {
    if (index(line, "(") == 0) return $NF
    s = line
    sub(/\)[^)]*$/, "", s)
    sub(/.*\(/, "", s)
    return s
}
function number(s) {
    return (s ~ /^0x/) ? hex(s) : s + 0
}
function rest(line) {
    sub(/^[^:]*: /, "", line)
    return line
}
function flush_sections(    i, k) {
    for (i = 1; i <= sections; i++) {
        printf "S\t%s\t%d\t%d\t%d\t%d\n", sname[i], schar[i], ssize[i], rcount[i] + 0, slines[i]
        for (k = 1; k <= rcount[i]; k++) print rel[i, k]
    }
    sections = 0
}
function flush_symbol() {
    if (have) {
        printf "Y\t%s\t%d\t%s\t%s\t%d\t%d\t%d\n", yname, slot, yvalue, ysection, ytype, ystorage, yaux
        printf "%s", aux
        slot += 1 + yaux
    }
    have = 0
    aux = ""
}
BEGIN {
    split("ABSOLUTE ADDR64 ADDR32 ADDR32NB REL32 REL32_1 REL32_2 REL32_3 REL32_4 REL32_5 SECTION SECREL SECREL7 TOKEN SREL32 PAIR SSPAN32", names, " ")
    for (i = 1; i <= 17; i++) kind["IMAGE_REL_AMD64_" names[i]] = i - 1
    mode = ""
    slot = 0
}
/^Sections \[/ { mode = "sections"; next }
/^Relocations \[/ { mode = "relocations"; next }
/^Symbols \[/ { mode = "symbols"; flush_sections(); next }
mode == "sections" && $1 == "Number:" { sections = $2 + 0; next }
mode == "sections" && $1 == "Name:" { sname[sections] = $2; next }
mode == "sections" && $1 == "RawDataSize:" { ssize[sections] = $2; next }
mode == "sections" && $1 == "LineNumberCount:" { slines[sections] = $2; next }
mode == "sections" && $1 == "Characteristics" { schar[sections] = hex(paren($0)); next }
mode == "relocations" && $1 == "Section" { current = paren($2) + 0; next }
mode == "relocations" && $1 ~ /^0x/ {
    if (!($2 in kind)) { print "unknown relocation " $2 > "/dev/stderr"; exit 1 }
    rcount[current]++
    rel[current, rcount[current]] = sprintf("R\t%d\t%d\t%d", hex($1), paren($0), kind[$2])
    next
}
mode == "symbols" && $1 == "Symbol" && $2 == "{" { flush_symbol(); have = 1; next }
mode == "symbols" && $1 == "Name:" && !inaux { yname = rest($0); next }
mode == "symbols" && $1 == "Value:" { yvalue = $2; next }
mode == "symbols" && $1 == "Section:" && !inaux { ysection = paren($0); next }
mode == "symbols" && $1 == "BaseType:" { base = hex(paren($0)); next }
mode == "symbols" && $1 == "ComplexType:" { ytype = hex(paren($0)) * 16 + base; next }
mode == "symbols" && $1 == "StorageClass:" { ystorage = hex(paren($0)); next }
mode == "symbols" && $1 == "AuxSymbolCount:" { yaux = $2; next }
mode == "symbols" && $1 == "AuxSectionDef" { inaux = "section"; next }
mode == "symbols" && $1 == "AuxWeakExternal" { inaux = "weak"; next }
mode == "symbols" && $1 == "AuxFileRecord" {
    for (i = 0; i < yaux; i++) aux = aux "A\tfile\n"
    inaux = "file"
    next
}
mode == "symbols" && $1 ~ /^Aux/ && $2 == "{" { aux = aux "A\topaque\n"; inaux = "opaque"; next }
inaux == "section" && $1 == "Length:" { alen = $2; next }
inaux == "section" && $1 == "RelocationCount:" { arel = $2; next }
inaux == "section" && $1 == "LineNumberCount:" { alines = $2; next }
inaux == "section" && $1 == "Checksum:" { asum = hex($2); next }
inaux == "section" && $1 == "Number:" { anum = $2; next }
inaux == "section" && $1 == "Selection:" { asel = number(paren($0)); next }
inaux == "weak" && $1 == "Linked:" { atag = paren($0); next }
inaux == "weak" && $1 == "Search:" { aflags = number(paren($0)); next }
inaux != "" && $1 == "}" {
    if (inaux == "section") aux = aux sprintf("A\tsection\t%d\t%d\t%d\t%d\t%d\t%d\n", alen, arel, alines, asum, anum, asel)
    if (inaux == "weak") aux = aux sprintf("A\tweak\t%d\t%d\n", atag, aflags)
    inaux = ""
    next
}
END { if (mode == "symbols") flush_symbol(); else flush_sections() }
