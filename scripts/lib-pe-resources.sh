# Windows resource fixtures for the internal PE linker. `pe_resource_inputs DIR`
# writes the payload files and resource scripts into DIR and compiles them
# with llvm-rc: `app.res` (icon and group icon, version data, a string table,
# RCDATA in two languages, string type and name IDs, arbitrary binary data)
# and `tree.res`, which holds the two resources the fixture object
# tools/pe-static-oracle/resources.s also carries as its own compiled tree
# (a named type and the UTF-8 code-page manifest). Payloads are fixed byte
# patterns, so the outputs are reproducible; tests/fixtures/pe-resources
# checks in `app.res` and the llvm-cvtres object of `tree.res` from here.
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
    printf '%s\r\n' \
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' \
        '<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">' \
        '  <application xmlns="urn:schemas-microsoft-com:asm.v3">' \
        '    <windowsSettings>' \
        '      <activeCodePage xmlns="http://schemas.microsoft.com/SMI/2019/WindowsSettings">UTF-8</activeCodePage>' \
        '    </windowsSettings>' \
        '  </application>' \
        '</assembly>' > "$1/manifest.xml" &&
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
    printf 'LANGUAGE 9, 1\n5 ASM "asm.bin"\n1 24 "manifest.xml"\n' > "$1/tree.rc" &&
    llvm-rc -no-preprocess "-fo$1/app.res" "$1/app.rc" &&
    llvm-rc -no-preprocess "-fo$1/tree.res" "$1/tree.rc"
}
