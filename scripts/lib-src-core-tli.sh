#!/usr/bin/env sh

# The build-invariance and lint emits use the same source roots and native
# Linux cfgs. A receipt binds the compared bytes to the inputs of that emit.
src_core_tli_sha256() {
    _sct_hash=$(sha256sum < "$1") || return 1
    printf '%s\n' "${_sct_hash%% *}"
}

src_core_tli_inputs() (
    _sct_host=$(uname -sm) || exit 1
    [ "$_sct_host" = 'Linux x86_64' ] || exit 1
    # External stdlib roots can introduce inputs outside the checkout.
    [ -z "${TYPELISP_STDLIB_ROOT:-}${TYPELISP_SYSROOT:-}${TYPELISP_EMBEDDED_STDLIB_SOURCE_MANIFEST:-}${TYPELISP_REMAP_PATH_PREFIX:-}" ] ||
        exit 1
    _sct_compiler=$(readlink -f -- "$1") || exit 1
    _sct_compiler_hash=$(src_core_tli_sha256 "$_sct_compiler") || exit 1
    _sct_source_dirs='src stdlib'
    # shellcheck disable=SC2086 # Fixed source directories of the emit.
    _sct_source_hashes=$(find -L $_sct_source_dirs -type f -exec sha256sum -- {} +) || exit 1
    _sct_manifest_hash=$(src_core_tli_sha256 typelisp.pkg) || exit 1
    _sct_source_hash=$(printf '%s\n' "$_sct_source_hashes" | LC_ALL=C sort | sha256sum) || exit 1
    _sct_lib=lib/x86_64-unknown-linux-gnu/stdlib.tli
    _sct_bin_dir=${_sct_compiler%/*}
    _sct_sysroot_hash=none
    for _sct_dir in "$_sct_bin_dir" "${_sct_bin_dir%/*}"; do
        if [ -f "$_sct_dir/$_sct_lib" ]; then
            _sct_sysroot_hash=$(src_core_tli_sha256 "$_sct_dir/$_sct_lib") || exit 1
            break
        fi
    done
    printf 'schema_version=1\nhost=%s\ncompiler_sha256=%s\nsources_sha256=%s\nmanifest_sha256=%s\nsysroot_sha256=%s\n' \
        "$_sct_host" "$_sct_compiler_hash" "${_sct_source_hash%% *}" "$_sct_manifest_hash" "$_sct_sysroot_hash"
)

src_core_tli_restore() (
    _sct_tli=$ROOT/target/build-invariance/src-core-tli/opt2-built/src_core.tli
    [ -s "$_sct_tli.receipt" ] || exit 1
    _sct_receipt=$(cat "$_sct_tli.receipt") || exit 1
    _sct_inputs=$(src_core_tli_inputs "$1") || exit 1
    # Copy before validating so lint owns a snapshot even if a later
    # invariance run removes and recreates its output directory.
    cp -- "$_sct_tli" "$2.tmp" || exit 1
    _sct_tli_hash=$(src_core_tli_sha256 "$2.tmp") || exit 1
    [ "$_sct_receipt" = "$(printf '%s\ntli_sha256=%s' "$_sct_inputs" "$_sct_tli_hash")" ] || exit 1
    mv -- "$2.tmp" "$2"
)
