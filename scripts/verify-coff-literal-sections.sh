#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
. "$ROOT/scripts/lib-native-link.sh"
gate_compiler

CLANG=$(find_clang) || fail "COFF literal section verification requires clang"
command -v llvm-readobj >/dev/null 2>&1 ||
    fail "COFF literal section verification requires llvm-readobj"

WORKDIR=target/exp/coff-literal-sections
mkdir -p "$WORKDIR"
SOURCE=tests/fixtures/coff_literal_sections.tl
ASSEMBLY="$WORKDIR/literals.s"
CLANG_OBJECT="$WORKDIR/clang.obj"
DIRECT_OBJECT="$WORKDIR/direct.obj"
FALLBACK="$WORKDIR/fallback.s"
LIST="$WORKDIR/artifacts.list"
PLAN="$WORKDIR/results.plan"

"$COMPILER" compile "$SOURCE" --target windows-x86_64 \
    --stdlib-root stdlib --no-prebuilt-stdlib --opt-level 2 -o "$ASSEMBLY"
# Keep the local literal names in the assembler's COFF symbol table.
"$CLANG" --target=x86_64-pc-windows-msvc -Wa,-L -c "$ASSEMBLY" -o "$CLANG_OBJECT"

printf '%s|%s|%s\n' "$SOURCE" "$DIRECT_OBJECT" "$FALLBACK" > "$LIST"
"$COMPILER" compile --batch "$LIST" --windows-coff-plan "$PLAN" \
    --target windows-x86_64 --stdlib-root stdlib --no-prebuilt-stdlib --opt-level 2
printf '%s|coff-object|%s|none|none\n' "$SOURCE" "$DIRECT_OBJECT" > "$WORKDIR/expected.plan"
cmp "$WORKDIR/expected.plan" "$PLAN" || fail "literal fixture did not use direct COFF emission"

verify_literals() {
    mode=$1
    object=$2
    llvm-readobj --sections --symbols --relocations "$object" > "$object.metadata"
    awk -v mode="$mode" '
        { sub(/\r$/, "") }
        /^  }/ { section = 0 }
        $1 == "Number:" { section = $2 }
        $1 == "Name:" {
            name = $2
            if (section) names[section] = name
        }
        $1 == "IMAGE_SCN_CNT_INITIALIZED_DATA" { initialized[section] = 1 }
        $1 == "IMAGE_SCN_MEM_READ" { readable[section] = 1 }
        $1 == "IMAGE_SCN_MEM_WRITE" { writable[section] = 1 }
        $1 == "Section:" {
            gsub(/[()]/, "", $3)
            symbol_section[name] = $3
        }
        # The extern calls bracket the loads of the float and string in main.
        $2 == "IMAGE_REL_AMD64_REL32" && !finished {
            if ($3 == "observe_float") active = 1
            else if (active && $3 == "observe_string") finished = 1
            else if (active) targets[++count] = $3
        }
        END {
            if (!finished || count != 2) exit 1
            if (mode == "clang" &&
                (targets[1] !~ /^\.L_tl_f64_/ || targets[2] !~ /^\.L_tl_str_data_/)) exit 1
            # The direct assembler uses a section symbol plus an addend for local labels.
            for (i = 1; i <= count; i++) {
                section = symbol_section[targets[i]]
                if (names[section] != ".rdata" || !initialized[section] ||
                    !readable[section] || writable[section]) exit 1
            }
        }
    ' "$object.metadata" || fail "expected both literal references in read-only COFF .rdata. See $object.metadata"
}

verify_literals clang "$CLANG_OBJECT"
verify_literals direct "$DIRECT_OBJECT"
echo "COFF string and float literals are read-only in both objects"
