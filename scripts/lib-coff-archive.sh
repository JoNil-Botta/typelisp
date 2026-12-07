#!/usr/bin/env sh

# write_coff_archive PREFIX DIR ARCHIVE OBJECT...: in DIR, write ARCHIVE as a
# Microsoft archive with the LLVM tools named by PREFIX ("" or "<suite>/").
# llvm-ar takes --format=coff from LLVM 19; older suites use llvm-lib. Some
# llvm-lib versions write a GNU archive even for COFF objects, so check for
# Microsoft's second "/" member independently of the TypeLisp reader.
write_coff_archive() (
    prefix=$1
    cd "$2" || return 1
    archive=$3
    shift 3
    rm -f "$archive"
    if "$prefix"llvm-ar --help 2>/dev/null | grep -q '=coff'; then
        "$prefix"llvm-ar --format=coff rcsD "$archive" "$@"
    elif command -v "$prefix"llvm-lib >/dev/null 2>&1; then
        MSYS2_ARG_CONV_EXCL='/out:' "$prefix"llvm-lib "/out:$archive" "$@"
    else
        return 1
    fi || return 1
    # The first member starts at byte 8 with a 60-byte header; the size
    # field is decimal and its payload is padded to an even boundary.
    size=$(dd if="$archive" bs=1 skip=56 count=10 2>/dev/null | tr -d ' ')
    case "$size" in ''|*[!0-9]*) return 1 ;; esac
    next=$((68 + size + size % 2))
    [ "$(dd if="$archive" bs=1 skip="$next" count=16 2>/dev/null)" = '/               ' ]
)
