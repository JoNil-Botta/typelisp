# Shared linked-binary scanner for LZSS source frames and TLCH catalog envelopes.
# The cache is shared by the analyzer and both scanner fixture temp-root modes.
stage0_payload_scanner() (
    _sps_compiler=${1:-${TYPELISP_BIN:-}}
    . "$ROOT/scripts/lib-stage0.sh"
    if [ -z "$_sps_compiler" ]; then
        _sps_compiler=$(stage0_compiler_path "$ROOT") || exit 1
        if [ ! -x "$_sps_compiler" ]; then
            _sps_compiler=$(resolve_stage0_compiler "$ROOT") || exit 1
        fi
    fi
    _sps_suffix=$(stage0_host_exe_suffix)
    cd "$ROOT" || exit 1
    _sps_source=tools/stage0-payload-scan
    _sps_compiler_hash=$(sha256sum < "$_sps_compiler") || exit 1
    _sps_hashes=$(find -L "$_sps_source" stdlib src -type f -exec sha256sum -- {} +) || exit 1
    _sps_key=$(printf '%s\n' "$_sps_compiler_hash" "$_sps_suffix" "$_sps_hashes" |
        LC_ALL=C sort | sha256sum) || exit 1
    _sps_cache="$ROOT/target/exp/stage0-payload-scan/${_sps_key%% *}"
    _sps_name="scan$_sps_suffix"
    _sps_bin="$_sps_cache/$_sps_name"
    if [ ! -x "$_sps_bin" ]; then
        mkdir -p "$_sps_cache" || exit 1
        _sps_tmp=$(mktemp -d "$_sps_cache/.build.XXXXXX") || exit 1
        trap 'rm -rf -- "$_sps_tmp"' EXIT
        trap 'exit 1' HUP INT TERM
        "$_sps_compiler" build "$_sps_source/main.tl" --no-prebuilt-stdlib \
            --stdlib-root stdlib --stdlib-root src -o "$_sps_tmp/$_sps_name" >&2 || exit 1
        [ -s "$_sps_tmp/$_sps_name" ] && [ -x "$_sps_tmp/$_sps_name" ] || exit 1
        # Publish a complete executable. A concurrent caller may have already
        # published the same key and be running it on Windows.
        mv -f -- "$_sps_tmp/$_sps_name" "$_sps_bin" || [ -x "$_sps_bin" ] || exit 1
    fi
    printf '%s\n' "$_sps_bin"
)

# Output: lzss streams/token bytes/static bytes/v3 streams/raw bytes, tlch
# envelopes/raw bytes/stream bytes/static bytes, or both sets on one line.
scan_stage0_payloads() {
    _scan_tool=${STAGE0_PAYLOAD_SCANNER:-}
    if [ -z "$_scan_tool" ]; then
        _scan_tool=$(stage0_payload_scanner) || return 1
    fi
    "$_scan_tool" "$1" "${2:-both}"
}

scan_stage0_lzss() {
    scan_stage0_payloads "$1" lzss
}
