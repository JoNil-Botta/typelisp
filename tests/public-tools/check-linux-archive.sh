#!/usr/bin/env sh
set -eu

compiler=$1
case_dir=$(CDPATH= cd -- "$2" && pwd)
manifest="$case_dir/pkg with spaces/typelisp.pkg"
output_dir="$case_dir/pkg with spaces/target/dev"
archive="$output_dir/libarchive_probe.a"
stamp="$archive.runtime-inputs"
original_path=$PATH
ar_tool=$(command -v ar)
llvm_tool=$(command -v llvm-ar || :)

tool_dir="$case_dir/archivers"
mkdir -p "$tool_dir"
cat > "$tool_dir/forbidden" <<'SH'
#!/bin/sh
set -eu
base=$(dirname "$0")
printf '%s\n' "$0 $*" >> "$base/calls"
exit 97
SH
for tool in ar llvm-ar ranlib as; do
    cp "$tool_dir/forbidden" "$tool_dir/$tool"
    chmod +x "$tool_dir/$tool"
done

build() {
    mask=$1
    (umask "$mask"; PATH="$tool_dir:$original_path" "$compiler" build \
        --manifest-path "$manifest" --target linux-x86_64 \
        --backend-mode "$mode" --opt-level 0) \
        > "$tool_dir/stdout" 2> "$tool_dir/stderr"
    test ! -s "$tool_dir/stderr"
    test ! -e "$tool_dir/calls"
}

for mode in scalar avx2; do
    build 077
    grep -q '^Built ' "$tool_dir/stdout"
    cp "$archive" "$tool_dir/expected.a"
    sleep 1
    rm -f "$archive" "$stamp" "$output_dir/archive_probe.o" "$output_dir/archive_probe.s"
    build 022
    grep -q '^Built ' "$tool_dir/stdout"
    cmp "$tool_dir/expected.a" "$archive"
    grep -qx 'archive-profile 9:gnu-ar-v1' "$stamp"
    if grep -q '^runtime artifact tool' "$stamp"; then
        echo 'owned archive freshness recorded an external command' >&2
        exit 1
    fi

    # Invalidate a legacy external-archiver freshness record once.
    sed 's/^archive-profile 9:gnu-ar-v1$/arg 4:rcsD/' "$stamp" > "$tool_dir/legacy-inputs"
    mv "$tool_dir/legacy-inputs" "$stamp"
    build 022
    grep -q '^Built ' "$tool_dir/stdout"
    grep -qx 'archive-profile 9:gnu-ar-v1' "$stamp"
    cmp "$tool_dir/expected.a" "$archive"
    build 022
    grep -q '^Fresh ' "$tool_dir/stdout"

    "$ar_tool" t "$archive" > "$tool_dir/gnu-members"
    test -s "$tool_dir/gnu-members"
    if test -n "$llvm_tool"; then
        "$llvm_tool" t "$archive" > "$tool_dir/llvm-members"
        cmp "$tool_dir/gnu-members" "$tool_dir/llvm-members"
    fi
    printf '%s reproducible and fresh\n' "$mode"
done

printf '%s\n' 'Linux deterministic archive checks passed'
