# Windows resources for PE links outside the internal linker.
#
# `pe_manifest_res DIR` writes `manifest.xml`, the bytes of the internal
# linker's default manifest (linker_pe_manifest's `default-text`: asInvoker
# and the UTF-8 code page), and `manifest.res`, the one-record compiled
# resource file the linker builds from it (RT_MANIFEST 1, language 1033).
# Every hand link of compiler output passes it, as the driver's host-linker
# route does, so no image loses the manifest. It needs only printf, wc and
# cat, so the bootstrap can use it. stage2-static-pe-link proves both files
# equal the linker's own.
#
# `pe_resource_inputs DIR` writes the resource fixtures and compiles them with
# llvm-rc: `app.res` (icon and group icon, version data, a string table,
# RCDATA in two languages, string type and name IDs, arbitrary binary data),
# `tree.res`, which holds the two resources the fixture object
# tools/pe-static-oracle/resources.s also carries as its own compiled tree (a
# named type and RT_HTML 2), and the manifest files. `ansi.xml` is a supplied
# manifest without the UTF-8 code page. Payloads are fixed byte patterns, so
# the outputs are reproducible; tests/fixtures/pe-resources checks in
# `app.res` and `tree.res` and the llvm-cvtres object of `tree.res`.
pe_le32() {
    printf "$(printf '\\%03o\\%03o\\%03o\\%03o' $(($1 & 255)) $(($1 >> 8 & 255)) \
        $(($1 >> 16 & 255)) $(($1 >> 24 & 255)))"
}

pe_manifest_res() {
    printf '%s\r\n' \
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' \
        '<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">' \
        '  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">' \
        '    <security>' \
        '      <requestedPrivileges>' \
        '        <requestedExecutionLevel level="asInvoker" uiAccess="false"/>' \
        '      </requestedPrivileges>' \
        '    </security>' \
        '  </trustInfo>' \
        '  <application xmlns="urn:schemas-microsoft-com:asm.v3">' \
        '    <windowsSettings>' \
        '      <activeCodePage xmlns="http://schemas.microsoft.com/SMI/2019/WindowsSettings">UTF-8</activeCodePage>' \
        '    </windowsSettings>' \
        '  </application>' \
        '</assembly>' > "$1/manifest.xml" || return $?
    _pe_size=$(wc -c < "$1/manifest.xml" | tr -d ' ')
    {
        # The empty header, then DataSize, HeaderSize 32, type 24, name 1,
        # DataVersion, MemoryFlags, language 1033, Version, Characteristics.
        printf '\000\000\000\000\040\000\000\000\377\377\000\000\377\377\000\000'
        printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
        pe_le32 "$_pe_size"
        printf '\040\000\000\000\377\377\030\000\377\377\001\000'
        printf '\000\000\000\000\000\000\011\004\000\000\000\000\000\000\000\000'
        cat "$1/manifest.xml"
        case $((_pe_size % 4)) in
            1) printf '\000\000\000' ;;
            2) printf '\000\000' ;;
            3) printf '\000' ;;
        esac
    } > "$1/manifest.res"
}

# Whether the COFF object (or bigobj) at $1 has a `.rsrc` section: the output
# of a published seed whose runtime still carries the manifest itself. Every
# Windows link of compiler output asks, so the whole section table is read in
# one od | awk pass: the compiler's object has thousands of sections, and a
# process per section costs minutes under MSYS2. A section matches when its
# 8-byte name starts with `.rsrc` (`.rsrc`, `.rsrc$01`, ...).
# scripts/verify-pe-resource-probe.sh is the self-test.
pe_object_has_resources() {
    _pe_machine=$(od -An -tu2 -N2 "$1" | tr -d ' ')
    if [ "$_pe_machine" = 0 ]; then
        _pe_count=$(od -An -tu4 -j44 -N4 "$1" | tr -d ' ')
        _pe_table=56
    else
        _pe_count=$(od -An -tu2 -j2 -N2 "$1" | tr -d ' ')
        _pe_table=20
    fi
    case "$_pe_count" in
        '' | *[!0-9]*) return 1 ;;
    esac
    [ "$_pe_count" -gt 0 ] || return 1
    od -An -v -tx1 -j "$_pe_table" -N $((40 * _pe_count)) "$1" | awk '
        {
            for (i = 1; i <= NF; i++) {
                if (n % 40 < 5) name = name tolower($i)
                if (n % 40 == 4) {
                    if (name == "2e72737263") { found = 1; exit }
                    name = ""
                }
                n++
            }
        }
        END { exit !found }
    '
}

pe_resource_bytes() {
    printf "$(awk -v n="$2" -v m="$3" \
        'BEGIN { for (i = 0; i < n; i++) printf "\\%03o", (i * m + 11) % 256 }')" > "$1"
}

pe_resource_inputs() {
    pe_resource_bytes "$1/rcdata.bin" 300 37 &&
    pe_resource_bytes "$1/rcdata-de.bin" 77 101 &&
    pe_resource_bytes "$1/custom.bin" 33 5 &&
    printf 'compiled tree payload' > "$1/asm.bin" &&
    # One 1x1 32-bit image: the 22-byte icon directory, then its bitmap.
    printf '\0\0\1\0\1\0\1\1\0\0\1\0\40\0\60\0\0\0\26\0\0\0' > "$1/app.ico" &&
    printf '\50\0\0\0\1\0\0\0\2\0\0\0\1\0\40\0\0\0\0\0\10\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0' >> "$1/app.ico" &&
    printf '\21\42\63\377\0\0\0\0' >> "$1/app.ico" &&
    pe_manifest_res "$1" &&
    # The default manifest without its application settings.
    { head -n 9 "$1/manifest.xml" && printf '%s\r\n' '</assembly>'; } > "$1/ansi.xml" &&
    cat > "$1/app.rc" <<'RC' &&
LANGUAGE 9, 1
1 ICON "app.ico"
7 RCDATA "rcdata.bin"
BLOB CUSTOM "custom.bin"
300 CUSTOM "custom.bin"
1 VERSIONINFO
FILEVERSION 1,2,3,4
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904B0"
    BEGIN
      VALUE "FileDescription", "resource fixture"
    END
  END
END
STRINGTABLE
BEGIN
  1 "first"
  2 "second"
END
LANGUAGE 7, 1
7 RCDATA "rcdata-de.bin"
RC
    printf 'LANGUAGE 9, 1\n5 ASM "asm.bin"\n2 23 "custom.bin"\n' > "$1/tree.rc" &&
    llvm-rc -no-preprocess "-fo$1/app.res" "$1/app.rc" &&
    llvm-rc -no-preprocess "-fo$1/tree.res" "$1/tree.rc"
}
