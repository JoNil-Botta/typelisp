#!/usr/bin/env sh
set -eu

# verify-stdlib.sh - verify canonical stdlib modules through --stdlib-root.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

usage() {
    cat >&2 <<'EOF'
usage: scripts/verify-stdlib.sh

Verifies canonical stdlib modules and fixtures through --stdlib-root.
EOF
}

case "$#" in
    0) ;;
    1)
        case "$1" in
            -h | --help) usage; exit 0 ;;
            *) usage; exit 2 ;;
        esac
        ;;
    *)
        usage
        exit 2
        ;;
esac

scripts/verify-qualified-module-macro-imports.sh

# Formatting owns template parsing, value dispatch, and conversion. I/O may
# delegate to that layer, but the dependency must never point back from the
# pure formatter into platform I/O or the two public entry points can drift.
if grep -Eq '^\(import stdlib\.io([ )]|$)' stdlib/format.tl; then
    echo "stdlib.format must not import stdlib.io" >&2
    exit 1
fi
if ! grep -Fxq '(import stdlib.format)' stdlib/io.tl; then
    echo "stdlib.io must import stdlib.format for print-format/println" >&2
    exit 1
fi
if grep -Eq '^\(defmacro \((format|named|format-value|format-expand|format-expand-call)([ )]|$)' stdlib/io.tl; then
    echo "stdlib.io must not define a second formatting dispatch path" >&2
    exit 1
fi

# Linux verifies through the GNU `as`/`ld` pipeline with libc linked for stdlib
# host FFI bindings; Windows (Git Bash / MSYS / Cygwin on the CI runner)
# verifies through the host-default native toolchain (`typelisp build` ->
# `clang`/`lld-link`).
HOST_OS=linux
case "$(uname -s)" in
    Linux*) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *)
        echo "stdlib verification is unsupported on this host" >&2
        exit 1
        ;;
esac

. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
STDLIB_NATIVE_LINK_CONFIGURED=0
STDLIB_ORIGINAL_LIB_SET=0
STDLIB_ORIGINAL_INCLUDE_SET=0
STDLIB_ORIGINAL_LIB=
STDLIB_ORIGINAL_INCLUDE=
if [ "${LIB+x}" = x ]; then
    STDLIB_ORIGINAL_LIB_SET=1
    STDLIB_ORIGINAL_LIB=$LIB
fi
if [ "${INCLUDE+x}" = x ]; then
    STDLIB_ORIGINAL_INCLUDE_SET=1
    STDLIB_ORIGINAL_INCLUDE=$INCLUDE
fi

stdlib_configure_native_link() {
    if [ "$STDLIB_NATIVE_LINK_CONFIGURED" -eq 0 ]; then
        configure_toolchain
        STDLIB_NATIVE_LINK_CONFIGURED=1
    fi
}

stdlib_restore_fixture_tool_env() {
    if [ "$HOST_OS" = windows ]; then
        if [ "$STDLIB_ORIGINAL_LIB_SET" -eq 1 ]; then
            LIB=$STDLIB_ORIGINAL_LIB
            export LIB
        else
            unset LIB
        fi
        if [ "$STDLIB_ORIGINAL_INCLUDE_SET" -eq 1 ]; then
            INCLUDE=$STDLIB_ORIGINAL_INCLUDE
            export INCLUDE
        else
            unset INCLUDE
        fi
    fi
}

stdlib_run_fixture_binary() {
    _bin=$1
    _stdin=$2
    _stdout=$3
    _stderr=$4
    (
        stdlib_restore_fixture_tool_env
        "$_bin" < "$_stdin" > "$_stdout" 2> "$_stderr"
    )
}

stdlib_host_path() {
    if [ "$HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
    else
        printf '%s\n' "$1"
    fi
}

. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_require_compiler
BOUNDED_POOL_LABEL=stdlib
. "$ROOT/scripts/lib-bounded-pool.sh"

STDLIB_WORKERS=${TYPELISP_STDLIB_WORKERS:-4}
case "$STDLIB_WORKERS" in
    1 | 2 | 3 | 4 | 5 | 6 | 7 | 8) ;;
    *)
        echo "invalid TYPELISP_STDLIB_WORKERS: $STDLIB_WORKERS (expected 1-8)" >&2
        exit 2
        ;;
esac

TYPELISP_BIN="$COMPILER" scripts/verify-codegen-cases.sh tests/codegen/for-source-macro.cases
TYPELISP_BIN="$COMPILER" scripts/verify-codegen-cases.sh --only 'secret-generation-*' tests/codegen/crypto-secret.cases
TYPELISP_BIN="$COMPILER" scripts/verify-codegen-cases.sh --only 'secret-copy-transfer-*' tests/codegen/crypto-secret.cases

# The generated `(hashmap K V)` modules are the only supported scalar hashmap
# surface. Keep the removed flat family spellings from returning in source,
# fixtures, scripts, or documentation. Split the literals so this guard does
# not match its own implementation.
legacy_hashmap_type_pattern='StringI64''Map|StringString''Map|I64I64''Map|I64String''Map'
legacy_hashmap_function_pattern='string-i64-''map-|string-string-''map-|i64-i64-''map-|i64-string-''map-'
legacy_hashmap_matches=$(grep -R -n -E \
    --include='*.tl' --include='*.md' --include='*.sh' \
    "($legacy_hashmap_type_pattern)|($legacy_hashmap_function_pattern)" \
    README.md SPEC.md benchmarks examples scripts src stdlib tests tools \
    2>/dev/null || true)
if [ -n "$legacy_hashmap_matches" ]; then
    echo "removed legacy hashmap surface is still referenced:" >&2
    printf '%s\n' "$legacy_hashmap_matches" >&2
    exit 1
fi

# Build a fixture .tl to a runnable binary (host-aware). Linux uses GNU as/ld;
# Windows builds a native executable via clang/lld-link. Build/link output is
# captured to <stem>.build.out / <stem>.build.err and `build_status` is set.
stdlib_build_fixture() {
    _src=$1
    _stem=$2
    shift 2
    build_status=0
    : > "$_stem.build.err"
    stdlib_configure_native_link
    set +e
    "$COMPILER" compile "$_src" --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) \
        --stdlib-root "$ROOT/stdlib" -o "$_stem.s" "$@" \
        > "$_stem.build.out" 2> "$_stem.build.err"
    build_status=$?
    if [ "$build_status" -eq 0 ]; then
        assemble_and_link "$COMPILER" "$_src" "$_stem.s" "$_stem.$NL_OBJ_EXT" "$_stem$NL_BIN_EXT" \
            >> "$_stem.build.out" 2>> "$_stem.build.err"
        build_status=$?
    fi
    set -e
}

# Build a fixture .tl to a runnable binary and run it with the supplied stdin
# file, capturing the program exit code in `got` and writing program
# stdout/stderr to <stem>.stdout / <stem>.stderr.
stdlib_build_run() {
    _src=$1
    _stem=$2
    _stdin=$3
    shift 3
    stdlib_build_fixture "$_src" "$_stem" "$@"
    if [ "$build_status" -eq 0 ]; then
        set +e
        stdlib_run_fixture_binary "$_stem$NL_BIN_EXT" "$_stdin" "$_stem.stdout" "$_stem.stderr"
        got=$?
        set -e
    fi
}

stdlib_runtime_gap_applies() {
    _gap_host=$1
    _host=$2
    [ "$_gap_host" = all ] || [ "$_gap_host" = "$_host" ]
}

verify_embedded_stdlib_payload() {
    TYPELISP_BIN=$COMPILER scripts/verify-embedded-stdlib-payload.sh
}

# Every canonical stdlib module must be listed here. Keep this manifest in sync
# with stdlib/README.md so new modules land with an explicit verification
# decision. Fixture files under stdlib/tests/ are covered by stdlib_test_manifest
# or stdlib_check_manifest.
stdlib_manifest() {
    cat <<'EOF'
arena.tl
atomic.tl
args.tl
asn1_der.tl
base64.tl
byte_buf.tl
byte_buf_core.tl
byte_le.tl
byte_reader.tl
clone.tl
checked_size.tl
comptime.tl
compress/adler32.tl
compress/deflate.tl
compress/zlib.tl
concurrency_registry.tl
core_macros.tl
crypto_aes_core.tl
crypto_aes128_gcm.tl
crypto_ghash_core.tl
crypto_hkdf_sha256.tl
crypto_hmac_sha256.tl
crypto_p256.tl
crypto_p256_ecdsa.tl
crypto_rsa_core.tl
crypto_rsa_verify.tl
crypto_random.tl
crypto_secret.tl
crypto_stack_scrub.tl
crypto_sha1_git.tl
crypto_sha256.tl
crypto_sha512.tl
generated/idna_unicode12_data.tl
idna_unicode12.tl
dense_list.tl
io_core.tl
io.tl
io_caller_result.tl
iterator.tl
env.tl
eq.tl
cpu.tl
fs.tl
fs_rooted_linux.tl
format.tl
format_writer_core.tl
ffi.tl
hash.tl
hashmap.tl
leb128.tl
net/dns/wire.tl
net/http_head_codec.tl
net/http_trailer.tl
net/http_trailer_policy.tl
net/http_types.tl
net/ip.tl
net/dns_name.tl
net/resolver_config.tl
net/resolver_config_linux.tl
net/tls_transcript.tl
net/tls_wire.tl
net/url.tl
net_windows_winsock.tl
ssh_known_hosts_parse.tl
ssh_wire_core.tl
json.tl
local_ipc.tl
local_ipc_fake.tl
local_ipc_linux.tl
net.tl
net_fake.tl
math.tl
msvc.tl
option.tl
pem.tl
process.tl
process_borrowed.tl
process_runtime.tl
profile.tl
queue.tl
random.tl
result.tl
runtime.tl
serialize.tl
set.tl
sort.tl
sync.tl
string.tl
string_utf8.tl
string_caller_result.tl
str_cat.tl
str_cat_runtime.tl
test.tl
thread.tl
time.tl
text_buf.tl
text_buf_borrowed.tl
text_buf_family.tl
vector.tl
x509.tl
x509_time.tl
EOF
}

# Pipe-separated fixture manifest:
#   fixture-path|expected-exit|expected-stdout|expected-stderr|stdin|optional-capability
#
# Use "-" for an empty stream, "literal:<text>" for exact inline text without a
# trailing newline, "printf:<escapes>" for printf-style escapes, "host-line:<text>"
# for one line using the host executable's newline convention, or a
# repository-relative path for exact stream bytes. The stdin and capability
# columns are optional; stdin defaults to "-". A runnable row may use
# `requires-runtime-gap:<host>:#NNNN:<stderr-substring>` only as metadata. This
# marker does not make failures pass; CI must run the row and fail on regression.
# `<host>` is `linux`, `windows`, or `all`.
stdlib_test_manifest() {
    cat <<'EOF'
stdlib/tests/arena_atomic_api.tl|42|-|-|-
stdlib/tests/arena_patterns.tl|42|-|-|-
stdlib/tests/idna_unicode12_api.tl|42|printf:lookup allocated bytes=0\n|-|-
stdlib/tests/byte_buf_api.tl|42|-|-
stdlib/tests/string_raw_copy_api.tl|42|-|-|-
stdlib/tests/byte_buf_live_extent.tl|42|-|-|literal:shared-equal
stdlib/tests/vector_live_extent.tl|42|-|-|literal:valid
stdlib/tests/wire_byte_buf_live_extent.tl|42|-|-|literal:tls-equal-one
stdlib/tests/raw_copy_api.tl|42|-|-
stdlib/tests/format_fixed_invalid_shape.tl|134|-|literal:format: invalid fixed float scale or precision|-
stdlib/tests/format_fixed_empty_digits.tl|134|-|literal:format: fixed float digits must not be empty|-
stdlib/tests/format_negative_precision.tl|134|-|literal:format: negative width or precision|-
stdlib/tests/byte_buf_core_api.tl|42|-|-
stdlib/tests/base64_api.tl|42|-|-|-
stdlib/tests/x509_api.tl|42|-|-|-
stdlib/tests/deflate_api.tl|42|-|-|-
stdlib/tests/zlib_api.tl|42|-|-|-
stdlib/tests/crypto_p256_api.tl|42|-|-|-
stdlib/tests/crypto_p256_ecdsa_api.tl|42|-|-|-
stdlib/tests/crypto_aes_api.tl|42|-|-|-
stdlib/tests/crypto_aes128_gcm_api.tl|42|-|-|-
stdlib/tests/crypto_aes128_gcm_parity.tl|42|-|-|-
stdlib/tests/crypto_hkdf_sha256_api.tl|42|-|-|-
stdlib/tests/crypto_hkdf_sha256_parity.tl|42|-|-|-
stdlib/tests/crypto_hmac_sha256_api.tl|42|-|-|-
stdlib/tests/crypto_hmac_sha256_parity.tl|42|-|-|-
stdlib/tests/crypto_secret_range_transfer.tl|42|-|-|-
stdlib/tests/crypto_rsa_core_api.tl|42|-|-|-
stdlib/tests/crypto_rsa_verify_api.tl|42|-|-|-
stdlib/tests/concurrency_registry_api.tl|42|-|-|-
stdlib/tests/concurrency_registry_exhaustion.tl|42|-|-|-
stdlib/tests/format_api.tl|42|-|-|-
stdlib/tests/local_ipc_api.tl|42|-|-|-
stdlib/tests/local_ipc_owner_api.tl|42|-|-|-
stdlib/tests/local_ipc_fake_forged_context.tl|134|-|printf:tl: array index out of bounds\n|-
stdlib/tests/format_debug_bytes.tl|42|-|-|-
stdlib/tests/format_debug_length_overflow.tl|134|-|literal:format: Debug output length overflow|-
stdlib/tests/format_primitive_debug.tl|42|-|-|-
stdlib/tests/format_exponent.tl|42|-|-|-
stdlib/tests/format_exponent_io.tl|42|printf:1.234e4\n|literal:1E-45|-
stdlib/tests/format_exponent_length_overflow.tl|134|-|literal:format: exponent output length overflow|-
stdlib/tests/format_pointer.tl|42|printf:0x0\n|literal:0x0000000000000000|-
stdlib/tests/format_float_precision.tl|42|-|-|-
stdlib/tests/format_float_precision_length_overflow.tl|134|-|literal:format: fixed float output length overflow|-
stdlib/tests/format_integer_radix.tl|42|-|-|-
stdlib/tests/format_integer_radix_io.tl|42|printf:0x2a/00000101\n|literal:0xFF|-
stdlib/tests/format_precision_io.tl|42|printf:abc/   tr\n1.25/-0000.00\n|literal:er/1.2|-
stdlib/tests/format_primitive_display.tl|42|-|-|-
stdlib/tests/io_float_parse_exact.tl|42|-|-|-
stdlib/tests/string_eq_lengths.tl|42|-|-|-
stdlib/tests/string_copy_lengths.tl|42|-|-|-
stdlib/tests/json_sequence_api.tl|42|-|-|-
stdlib/tests/string_utf8_api.tl|42|-|-|-
stdlib/tests/utf8_process_api.tl|42|-|-|-
stdlib/tests/http_head_codec.tl|42|-|-|-
stdlib/tests/http_trailer.tl|42|-|-|-
stdlib/tests/http_trailer_policy.tl|42|-|-|-
stdlib/tests/net_ip_api.tl|42|-|-|-
stdlib/tests/net_resolver_config_api.tl|42|-|-|-
stdlib/tests/net_api.tl|42|-|-|-
stdlib/tests/net_owner_api.tl|42|-|-|-
stdlib/tests/net_tls_wire_api.tl|42|-|-|-
stdlib/tests/net_tls_transcript_api.tl|42|-|-|-
stdlib/tests/net_tls_transcript_parity.tl|42|-|-|-
stdlib/tests/net_tls_wire_encode_reject.tl|134|-|printf:tl: array index out of bounds\n|-
stdlib/tests/net_url_api.tl|42|-|-|-
stdlib/tests/ssh_known_hosts_parse_api.tl|42|-|-|-
stdlib/tests/ssh_wire_core_api.tl|42|-|-|-
stdlib/tests/format_negative_dynamic_precision.tl|134|-|literal:format: precision count must be nonnegative|-
stdlib/tests/format_negative_dynamic_width.tl|134|-|literal:format: dynamic width argument must be nonnegative|-
stdlib/tests/io_stdio_lines.tl|42|printf:stdout-line\n|printf:stderr-line\n|printf:alpha\n\nomega
stdlib/tests/io_stdio_bytes.tl|42|-|-|literal:abcdef
stdlib/tests/process_api.tl|42|-|-|-
stdlib/tests/process_runtime.tl|42|-|-
stdlib/tests/process_argv.tl|42|-|-|-
stdlib/tests/process_runtime_stderr.tl|42|-|-
stdlib/tests/process_exact_env.tl|42|-|-|-
stdlib/tests/profile_concurrent_api.tl|42|-|-|-
stdlib/tests/queue_api.tl|42|-|-
stdlib/tests/result_api.tl|42|-|-|-
stdlib/tests/sync_api.tl|42|-|-
stdlib/tests/sync_mutex_authority.tl|42|-|-
stdlib/tests/sync_mutex_exhaustion.tl|42|-|-
stdlib/tests/thread_api.tl|42|-|-|-
stdlib/tests/test_assert_failure.tl|134|-|literal:stdlib test failure message: expected 2, found 1
stdlib/tests/vector_api.tl|42|-|-|-
EOF
}

# Pipe-separated check-only fixture manifest:
#   fixture-path|expected-status|expected-stderr-snippet|optional-capability
#
# Use these for stdlib fixtures that only need the typechecker, including
# platform-independent with-arena policy tests. The expected status is `fail`
# or `pass`; failure rows must include a diagnostic substring that should
# appear on stderr. Pass rows may use "-" for the diagnostic field.
stdlib_check_manifest() {
    cat <<'EOF'
stdlib/tests/dns_wire.tl|pass|-
stdlib/tests/net_conformance.tl|pass|-
stdlib/tests/arena_policy_escape_string.tl|fail|cannot escape with-arena 'inner'
stdlib/tests/arena_policy_escape_text_buf.tl|fail|cannot escape with-arena 'inner'
stdlib/tests/comptime_api.tl|pass|-
stdlib/tests/concurrency_registry_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/concurrency_registry_test_helpers_reject.tl|fail|unbound name registry.concurrency-test-close-ok
stdlib/tests/comptime_string_literal_reject.tl|fail|expr-string-value expects a string literal Expr
stdlib/tests/args_api.tl|pass|-
stdlib/tests/core_macros_api.tl|pass|-
stdlib/tests/crypto_sha1_git_inline.tl|pass|-
stdlib/tests/crypto_sha1_git_unsafe_adapter_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_sha256_inline.tl|pass|-
stdlib/tests/crypto_sha256_unsafe_adapter_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_hkdf_sha256_construct_reject.tl|fail|construction of sealed handle type stdlib.crypto_hkdf_sha256/HkdfSha256Prk
stdlib/tests/crypto_hkdf_sha256_consumer_reject.tl|fail|construction of sealed handle type stdlib.crypto_hkdf_sha256/HkdfSha256Prk
stdlib/tests/crypto_hkdf_sha256_view_reject.tl|fail|opaque type
stdlib/tests/crypto_hkdf_sha256_okm_reject.tl|fail|construction of sealed handle type stdlib.crypto_hkdf_sha256/HkdfSha256Okm
stdlib/tests/crypto_hkdf_sha256_okm_view_reject.tl|fail|opaque type
stdlib/tests/crypto_hkdf_sha256_okm_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_hkdf_sha256_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_stdlib.crypto_hkdf_sha256/HkdfSha256Prk at clone.deep
stdlib/tests/crypto_hkdf_sha256_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_hmac_sha256_storage_reject.tl|fail|opaque type
stdlib/tests/crypto_hmac_sha256_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_hmac_sha256_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_stdlib.crypto_hmac_sha256/HmacSha256State at clone.deep
stdlib/tests/crypto_hmac_sha256_secret_tag_reject.tl|fail|type mismatch
stdlib/tests/net_tls_transcript_construct_reject.tl|fail|opaque type
stdlib/tests/net_tls_transcript_project_reject.tl|fail|opaque type
stdlib/tests/net_tls_transcript_escape_reject.tl|fail|region-tagged value cannot escape with-arena
stdlib/tests/crypto_aes_core_inline.tl|pass|-
stdlib/tests/crypto_aes128_gcm_support.tl|pass|-
stdlib/tests/crypto_aes128_gcm_inline.tl|pass|-
stdlib/tests/crypto_aes128_gcm_kat_inline.tl|pass|-
stdlib/tests/crypto_aes128_gcm_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_stdlib.crypto_aes128_gcm/GcmKey at clone.deep
stdlib/tests/crypto_aes128_gcm_format_reject.tl|fail|format: unsupported nominal type
stdlib/tests/crypto_aes128_gcm_key_reuse_reject.tl|fail|use of moved value `key`
stdlib/tests/crypto_aes128_gcm_tag_reject.tl|fail|argument 5 type mismatch
stdlib/tests/crypto_aes128_gcm_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_ghash_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_aes_fips_inline.tl|pass|-
stdlib/tests/crypto_aes_kat_inline.tl|pass|-
stdlib/tests/crypto_aes_lifecycle_inline.tl|pass|-
stdlib/tests/crypto_aes_work_inline.tl|pass|-
stdlib/tests/crypto_aes_key_reuse_reject.tl|fail|use of moved value `key`
stdlib/tests/crypto_aes_variant_reject.tl|fail|argument 1 type mismatch
stdlib/tests/crypto_aes_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_stdlib.crypto_aes_core/Aes128Schedule at clone.deep
stdlib/tests/crypto_aes_format_reject.tl|fail|format: unsupported nominal type struct_stdlib.crypto_aes_core/Aes256Schedule
stdlib/tests/crypto_aes_raw_reject.tl|fail|cannot hold by value the opaque type stdlib.crypto_secret/SecretStorage
stdlib/tests/crypto_aes_rounds_reject.tl|fail|encrypt-checked! requires unsafe context
stdlib/tests/crypto_aes_composed_reject.tl|fail|encrypt-composed-128! requires unsafe context
stdlib/tests/crypto_secret_inline.tl|pass|-
stdlib/tests/crypto_secret_unsafe_accessor_reject.tl|fail|crypto_secret/fixed-read-pointer requires unsafe context
stdlib/tests/crypto_secret_storage_read_reject.tl|fail|cannot hold by value the opaque type stdlib.crypto_secret/SecretStorage
stdlib/tests/crypto_secret_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_stdlib.crypto_secret/SecretFixed at clone.deep
stdlib/tests/crypto_secret_use_after_close_reject.tl|fail|use of moved value `owner`
stdlib/tests/env_nonmatching_count_unsafe_reject.tl|fail|env/linux-nonmatching-count requires unsafe context
stdlib/tests/env_rebuild_unsafe_reject.tl|fail|env/linux-rebuild! requires unsafe context
stdlib/tests/env_rebuild_alias_unsafe_reject.tl|fail|e/linux-rebuild! requires unsafe context
stdlib/tests/env_rebuild_function_value_reject.tl|fail|env/linux-rebuild! is an unsafe callable and cannot be used as a plain function value
stdlib/tests/env_unlock_unsafe_reject.tl|fail|env/linux-unlock! requires unsafe context
stdlib/tests/crypto_sha512_inline.tl|pass|-
stdlib/tests/crypto_sha512_unsafe_adapter_reject.tl|fail|requires unsafe context
stdlib/tests/env_api.tl|pass|-
stdlib/tests/local_ipc_forged_connection_reject.tl|fail|construction of sealed handle type stdlib.local_ipc/LocalIpcConnection
stdlib/tests/local_ipc_connection_copy_reject.tl|fail|cleanup-required resource already has a cleanup owner
stdlib/tests/local_ipc_raw_helper_reject.tl|fail|local_ipc/io-once requires unsafe context
stdlib/tests/net_owner_copy_reject.tl|fail|cleanup-required resource already has a cleanup owner
stdlib/tests/net_owner_forge_reject.tl|fail|construction of sealed handle type stdlib.net/TcpStream
stdlib/tests/net_raw_helper_reject.tl|fail|net/publish requires unsafe context
stdlib/tests/local_ipc_linux_api.tl|pass|-
stdlib/tests/format_nonliteral_template_reject.tl|fail|format: template must be a string literal
stdlib/tests/format_println_nonliteral_template_reject.tl|fail|format: template must be a string literal
stdlib/tests/format_eprintln_nonliteral_template_reject.tl|fail|format: template must be a string literal
stdlib/tests/format_writeln_nonliteral_template_reject.tl|fail|format: template must be a string literal
stdlib/tests/format_writeln_missing_writer_reject.tl|fail|macro call has too few arguments
stdlib/tests/format_bare_capture_reject.tl|fail|format: bare '_' is not a captured identifier
stdlib/tests/format_duplicate_named_reject.tl|fail|format: duplicate named argument name
stdlib/tests/format_debug_nominal_reject.tl|fail|format: Debug is not implemented for nominal type
stdlib/tests/format_debug_pointer_safe_reject.tl|fail|requires unsafe context
stdlib/tests/string_raw_substring_reject.tl|fail|requires unsafe context
stdlib/tests/string_raw_integer_byte_reject.tl|fail|requires unsafe context
stdlib/tests/string_raw_integer_digits_reject.tl|fail|requires unsafe context
stdlib/tests/format_raw_fill_reject.tl|fail|requires unsafe context
stdlib/tests/format_raw_copy_reject.tl|fail|requires unsafe context
stdlib/tests/format_raw_debug_read_reject.tl|fail|requires unsafe context
stdlib/tests/format_raw_debug_length_reject.tl|fail|requires unsafe context
stdlib/tests/format_raw_debug_write_reject.tl|fail|requires unsafe context
stdlib/tests/format_raw_debug_byte_reject.tl|fail|requires unsafe context
stdlib/tests/format_raw_debug_render_reject.tl|fail|requires unsafe context
stdlib/tests/format_debug_tuple_reject.tl|fail|format: Debug is not implemented for type tuple_
stdlib/tests/format_debug_box_reject.tl|fail|format: Debug is not implemented for type box_
stdlib/tests/format_exponent_bool_reject.tl|fail|format: 'e' selector requires an integer or float argument; got bool
stdlib/tests/format_exponent_char_reject.tl|fail|format: 'E' selector requires an integer or float argument; got char
stdlib/tests/format_exponent_nominal_reject.tl|fail|format: 'e' selector requires an integer or float argument
stdlib/tests/format_exponent_pointer_reject.tl|fail|format: 'e' selector requires an integer or float argument
stdlib/tests/format_exponent_reference_reject.tl|fail|format: 'E' selector requires an integer or float argument
stdlib/tests/format_exponent_string_reject.tl|fail|format: 'e' selector requires an integer or float argument; got String
stdlib/tests/format_dynamic_precision_integer_type_reject.tl|fail|format: dynamic precision argument must have exact type i64
stdlib/tests/format_dynamic_precision_index_reject.tl|fail|format: dynamic precision argument index is out of range: 2
stdlib/tests/format_dynamic_precision_type_reject.tl|fail|format: dynamic precision argument must have exact type i64
stdlib/tests/format_dynamic_width_index_reject.tl|fail|format: dynamic width argument index is out of range: 2
stdlib/tests/format_dynamic_width_type_reject.tl|fail|format: dynamic width argument must have exact type i64
stdlib/tests/format_index_out_of_range_reject.tl|fail|format: positional argument index is out of range: 2
stdlib/tests/format_index_overflow_reject.tl|fail|format: positional argument index overflow
stdlib/tests/format_inner_whitespace_reject.tl|fail|format: whitespace is only allowed immediately before '}'
stdlib/tests/format_malformed_capture_reject.tl|fail|format: malformed captured argument identifier
stdlib/tests/format_malformed_index_reject.tl|fail|format: malformed positional argument index
stdlib/tests/format_multibyte_fill_reject.tl|fail|format: fill must be exactly one TypeLisp byte before alignment
stdlib/tests/format_named_nonidentifier_reject.tl|fail|format: named argument name must be an identifier
stdlib/tests/format_non_ascii_whitespace_reject.tl|fail|format: placeholder names and whitespace are ASCII-only
stdlib/tests/format_owner_ambiguous_reject.tl|fail|format: ambiguous owner hooks for
stdlib/tests/format_owner_missing_reject.tl|fail|format: unsupported nominal type
stdlib/tests/format_owner_wrong_signature_reject.tl|fail|format: owner hook has wrong signature for
stdlib/tests/format_positional_after_named_reject.tl|fail|format: positional argument follows named argument
stdlib/tests/format_precision_duplicate_dollar_reject.tl|fail|format: malformed, duplicated, or out-of-order format specifier
stdlib/tests/format_precision_duplicate_star_reject.tl|fail|format: malformed, duplicated, or out-of-order format specifier
stdlib/tests/format_precision_missing_reject.tl|fail|format: precision requires a count or '*'
stdlib/tests/format_precision_negative_literal_reject.tl|fail|format: malformed precision count
stdlib/tests/format_precision_overflow_reject.tl|fail|format: precision integer overflow
stdlib/tests/format_precision_unknown_capture_reject.tl|fail|typecheck: unbound name missing
stdlib/tests/format_plus_nonnumeric_reject.tl|fail|format: '+' sign requires a numeric argument
stdlib/tests/format_radix_bool_reject.tl|fail|requires a fixed-width integer argument; got
stdlib/tests/format_radix_char_reject.tl|fail|requires a fixed-width integer argument; got
stdlib/tests/format_radix_f32_reject.tl|fail|requires a fixed-width integer argument; got
stdlib/tests/format_radix_f64_reject.tl|fail|requires a fixed-width integer argument; got
stdlib/tests/format_radix_nominal_reject.tl|fail|requires a fixed-width integer argument; got
stdlib/tests/format_radix_pointer_reject.tl|fail|requires a fixed-width integer argument; got
stdlib/tests/format_radix_reference_reject.tl|fail|requires a fixed-width integer argument; got
stdlib/tests/format_radix_string_reject.tl|fail|requires a fixed-width integer argument; got
stdlib/tests/format_raw_capture_reject.tl|fail|format: Rust raw identifiers use the TypeLisp spelling without 'r#'
stdlib/tests/format_specifier_order_reject.tl|fail|format: malformed, duplicated, or out-of-order format specifier
stdlib/tests/format_star_precision_too_few_reject.tl|fail|format: not enough arguments for placeholders
stdlib/tests/format_too_few_args_reject.tl|fail|format: not enough arguments for placeholders
stdlib/tests/format_too_many_args_reject.tl|fail|format: not enough placeholders for arguments
stdlib/tests/format_unknown_capture_reject.tl|fail|typecheck: unbound name missing
stdlib/tests/format_unused_named_reject.tl|fail|format: unused named argument unused
stdlib/tests/format_width_overflow_reject.tl|fail|format: width integer overflow
stdlib/tests/fs_api.tl|pass|-
stdlib/tests/core_macros_cond_flat_reject.tl|fail|typecheck: ExprClause macro operand expects bracket syntax
stdlib/tests/core_macros_cond_missing_else.tl|fail|cond requires a final [else ...] arm
stdlib/tests/core_macros_cond_else_not_final.tl|fail|cond allows [else ...] only as the final arm
stdlib/tests/core_macros_cond_non_bool.tl|fail|typecheck: if condition must be bool
stdlib/tests/core_macros_cond_branch_mismatch.tl|fail|typecheck: if branches must match
stdlib/tests/arena_policy_escape_text_buf_borrowed.tl|fail|typecheck: reference value would escape lexical scope
stdlib/tests/io_stdio_pipe_short_read.tl|pass|-
stdlib/tests/io_caller_result_escape.tl|fail|typecheck: reference value would escape lexical scope
stdlib/tests/math_sqrt_non_float_reject.tl|fail|math.sqrt: expected f64 or f32, found i64
stdlib/tests/math_exp_non_float_reject.tl|fail|math.exp: expected f64 or f32, found i64
stdlib/tests/math_log_non_float_reject.tl|fail|math.log: expected f64 or f32, found i64
stdlib/tests/math_pow_non_float_reject.tl|fail|math.pow: expected f64 or f32, found i64
stdlib/tests/math_pow_mismatched_types_reject.tl|fail|math.pow: exponent type must match base type f64, found f32
stdlib/tests/math_mul_add_non_float_reject.tl|fail|math.mul-add: expected f64 or f32, found i64
stdlib/tests/math_mul_add_mismatched_types_reject.tl|fail|math.mul-add: operand types must match f64, found f32
stdlib/tests/msvc_api.tl|pass|-
stdlib/tests/hashmap_value_borrow_escape.tl|fail|typecheck: reference value would escape lexical scope
stdlib/tests/hashmap_value_borrow_insert_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_value_borrow_remove_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_value_borrow_put_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_value_borrow_resize_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_mut_borrow_insert_or_update_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_mut_entry_double_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_mut_entry_put_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_mut_entry_resize_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_mut_entry_value_borrow_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_macro_value_borrow_insert_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/hashmap_macro_mut_entry_insert_live.tl|fail|typecheck: cannot mutably borrow borrowed place `m`
stdlib/tests/core_macros_for_missing_protocol.tl|fail|is missing protocol function
stdlib/tests/core_macros_for_offset_slots_reject.tl|fail|is missing protocol function iterator
stdlib/tests/core_macros_for_owned_dyn_array_reject.tl|fail|sources must be borrowed: write (& source) or (&mut source)
stdlib/tests/core_macros_any_missing_predicate.tl|fail|any? expects one unannotated binding clause [name source] followed by one predicate
stdlib/tests/process_borrowed_escape.tl|fail|typecheck: reference value would escape lexical scope
stdlib/tests/queue_cleanup_element_reject.tl|fail|queue.deque: cleanup-owning element type struct_QueueCleanupElement is unsupported
stdlib/tests/string_caller_result_escape.tl|fail|typecheck: reference value would escape lexical scope
stdlib/tests/vector_native_slice_escape.tl|fail|typecheck: reference value would escape lexical scope
stdlib/tests/vector_native_slice_grow_live.tl|fail|typecheck: cannot mutably borrow borrowed place `items`
stdlib/tests/vector_native_slice_split_grow_live.tl|fail|typecheck: cannot mutably borrow borrowed place `items`
stdlib/tests/vector_native_slice_alias_reject.tl|fail|typecheck: cannot immutably borrow mutably borrowed place `items`
stdlib/tests/string_raw_copy_reject.tl|fail|requires unsafe context
stdlib/tests/string_raw_owned_copy_reject.tl|fail|requires unsafe context
stdlib/tests/string_raw_borrowed_copy_reject.tl|fail|requires unsafe context
stdlib/tests/string_raw_copy_alias_reject.tl|fail|requires unsafe context
stdlib/tests/string_raw_copy_function_value_reject.tl|fail|is an unsafe callable and cannot be used as a plain function value
EOF
}

WORKDIR="$ROOT/target/stdlib-verify"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

verify_embedded_stdlib_payload

EXPECTED="$WORKDIR/expected-stdlib-files.txt"
ACTUAL="$WORKDIR/actual-stdlib-files.txt"

stdlib_manifest | sort > "$EXPECTED"
find stdlib -type f -name '*.tl' ! -path 'stdlib/tests/*' |
    sed 's#^stdlib/##' |
    sort > "$ACTUAL"

if ! cmp -s "$EXPECTED" "$ACTUAL"; then
    echo "stdlib verification manifest is out of date" >&2
    echo "expected modules:" >&2
    sed 's/^/  /' "$EXPECTED" >&2
    echo "actual modules:" >&2
    sed 's/^/  /' "$ACTUAL" >&2
    if command -v diff >/dev/null 2>&1; then
        diff -u "$EXPECTED" "$ACTUAL" >&2 || true
    fi
    exit 1
fi

TYPELISP_BIN="$COMPILER" scripts/check-stdlib-concat-lint.sh

TEST_MANIFEST="$WORKDIR/stdlib-test-manifest.psv"
CHECK_MANIFEST="$WORKDIR/stdlib-check-manifest.psv"
TEST_EXPECTED="$WORKDIR/expected-stdlib-tests.txt"
TEST_ACTUAL="$WORKDIR/actual-stdlib-tests.txt"

stdlib_test_manifest > "$TEST_MANIFEST"
stdlib_check_manifest > "$CHECK_MANIFEST"
{
    sed '/^#/d;/^$/d;s/|.*$//' "$TEST_MANIFEST"
    sed '/^#/d;/^$/d;s/|.*$//' "$CHECK_MANIFEST"
} | sort > "$TEST_EXPECTED"
find stdlib/tests -type f -name '*.tl' | sort > "$TEST_ACTUAL"

if ! cmp -s "$TEST_EXPECTED" "$TEST_ACTUAL"; then
    echo "stdlib test manifest is out of date" >&2
    echo "expected fixtures:" >&2
    sed 's/^/  /' "$TEST_EXPECTED" >&2
    echo "actual fixtures:" >&2
    sed 's/^/  /' "$TEST_ACTUAL" >&2
    if command -v diff >/dev/null 2>&1; then
        diff -u "$TEST_EXPECTED" "$TEST_ACTUAL" >&2 || true
    fi
    exit 1
fi

show_streams() {
    _stdout=$1
    _stderr=$2
    if [ -s "$_stdout" ]; then
        echo "stdout:" >&2
        sed 's/^/  /' "$_stdout" >&2
    fi
    if [ -s "$_stderr" ]; then
        echo "stderr:" >&2
        sed 's/^/  /' "$_stderr" >&2
    fi
}

compare_stream() {
    _case=$1
    _kind=$2
    _spec=$3
    _actual=$4
    _stdout=$5
    _stderr=$6

    if [ "$_spec" = "-" ]; then
        if [ -s "$_actual" ]; then
            echo "FAIL: $_case wrote unexpected $_kind" >&2
            show_streams "$_stdout" "$_stderr"
            return 1
        fi
        return 0
    fi

    case "$_spec" in
        literal:*)
            _expected_literal=${_spec#literal:}
            if ! printf '%s' "$_expected_literal" | cmp -s - "$_actual"; then
                echo "FAIL: $_case $_kind differed from inline literal expectation" >&2
                show_streams "$_stdout" "$_stderr"
                return 1
            fi
            return 0
            ;;
        printf:*)
            _expected_printf=${_spec#printf:}
            if ! printf '%b' "$_expected_printf" | cmp -s - "$_actual"; then
                echo "FAIL: $_case $_kind differed from inline printf expectation" >&2
                show_streams "$_stdout" "$_stderr"
                return 1
            fi
            return 0
            ;;
        host-line:*)
            _expected_line=${_spec#host-line:}
            if [ "$HOST_OS" = windows ]; then
                if ! printf '%s\r\n' "$_expected_line" | cmp -s - "$_actual"; then
                    echo "FAIL: $_case $_kind differed from host-line expectation" >&2
                    show_streams "$_stdout" "$_stderr"
                    return 1
                fi
            else
                if ! printf '%s\n' "$_expected_line" | cmp -s - "$_actual"; then
                    echo "FAIL: $_case $_kind differed from host-line expectation" >&2
                    show_streams "$_stdout" "$_stderr"
                    return 1
                fi
            fi
            return 0
            ;;
    esac

    _expected="$ROOT/$_spec"
    if [ ! -f "$_expected" ]; then
        echo "FAIL: $_case expected $_kind fixture is missing: $_spec" >&2
        return 1
    fi

    if ! cmp -s "$_expected" "$_actual"; then
        echo "FAIL: $_case $_kind differed from $_spec" >&2
        if command -v diff >/dev/null 2>&1; then
            diff -u "$_expected" "$_actual" >&2 || true
        else
            show_streams "$_stdout" "$_stderr"
        fi
        return 1
    fi
}

materialize_stream() {
    _case=$1
    _kind=$2
    _spec=$3
    _output=$4

    if [ "$_spec" = "-" ]; then
        : > "$_output"
        return 0
    fi

    case "$_spec" in
        literal:*)
            printf '%s' "${_spec#literal:}" > "$_output"
            return 0
            ;;
        printf:*)
            printf '%b' "${_spec#printf:}" > "$_output"
            return 0
            ;;
        host-line:*)
            if [ "$HOST_OS" = windows ]; then
                printf '%s\r\n' "${_spec#host-line:}" > "$_output"
            else
                printf '%s\n' "${_spec#host-line:}" > "$_output"
            fi
            return 0
            ;;
    esac

    _source="$ROOT/$_spec"
    if [ ! -f "$_source" ]; then
        echo "FAIL: $_case $_kind fixture is missing: $_spec" >&2
        return 1
    fi
    cp "$_source" "$_output"
}

RUN_ROOT="$WORKDIR/run"
POOL_DIR="$WORKDIR/pool"
POOL_JOBS_DIR="$WORKDIR/pool-jobs"
POOL_QUEUE="$WORKDIR/pool.queue"
mkdir -p "$RUN_ROOT" "$POOL_JOBS_DIR"
: > "$POOL_QUEUE"

# Hoist toolchain discovery once before launching workers so Windows does not
# re-probe clang/lld-link inside each worker subshell.
stdlib_configure_native_link

PATH_SEP=:
[ "$HOST_OS" = windows ] && PATH_SEP=';'
unset TYPELISP_STDLIB_TEST_MISSING_854
export TYPELISP_STDLIB_TEST_EMPTY=
export TYPELISP_STDLIB_TEST_VALUE=env-value-854
export TYPELISP_STDLIB_TEST_PATH="one${PATH_SEP}two${PATH_SEP}three"

SDK_ROOT_POSIX="$WORKDIR/fake-windows-sdk"
SDK_VERSION=10.0.99999.0
mkdir -p \
    "$SDK_ROOT_POSIX/Include/$SDK_VERSION/ucrt" \
    "$SDK_ROOT_POSIX/Include/$SDK_VERSION/um" \
    "$SDK_ROOT_POSIX/Include/$SDK_VERSION/shared" \
    "$SDK_ROOT_POSIX/Lib/$SDK_VERSION/ucrt/x64" \
    "$SDK_ROOT_POSIX/Lib/$SDK_VERSION/um/x64" \
    "$SDK_ROOT_POSIX/bin/$SDK_VERSION/x64"
if [ "$HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
    export WindowsSdkDir="$(cygpath -m "$SDK_ROOT_POSIX")"
else
    export WindowsSdkDir="$SDK_ROOT_POSIX"
fi
export WindowsSDKVersion="$SDK_VERSION"

run_count=0
while IFS='|' read -r fixture want stdout_spec stderr_spec stdin_spec extra; do
    case "$fixture" in
        '' | \#*) continue ;;
    esac

    runtime_gap_host=
    runtime_gap_issue=
    runtime_gap_stderr=
    case "${extra:-}" in
        '') ;;
        requires-runtime-gap:*:#*:*)
            runtime_gap=${extra#requires-runtime-gap:}
            runtime_gap_host=${runtime_gap%%:*}
            runtime_gap_rest=${runtime_gap#*:}
            runtime_gap_issue=${runtime_gap_rest%%:*}
            runtime_gap_stderr=${runtime_gap_rest#*:}
            case "$runtime_gap_host" in
                linux | windows | all) ;;
                *)
                    echo "FAIL: malformed stdlib runtime gap host for $fixture: $extra" >&2
                    exit 1
                    ;;
            esac
            ;;
        requires-runtime-gap:*)
            echo "FAIL: malformed stdlib runtime gap marker for $fixture: $extra" >&2
            exit 1
            ;;
        *)
            echo "FAIL: malformed stdlib test manifest row has too many fields: $fixture" >&2
            exit 1
            ;;
    esac

    if [ -z "${stdin_spec:-}" ]; then
        stdin_spec=-
    fi

    if [ -z "$want" ] || [ -z "$stdout_spec" ] || [ -z "$stderr_spec" ]; then
        echo "FAIL: malformed stdlib test manifest row: $fixture" >&2
        exit 1
    fi

    case "$fixture" in
        stdlib/tests/*.tl) ;;
        *)
            echo "FAIL: stdlib test fixture must live under stdlib/tests/: $fixture" >&2
            exit 1
            ;;
    esac

    if [ ! -f "$fixture" ]; then
        echo "FAIL: stdlib test fixture is missing: $fixture" >&2
        exit 1
    fi

    run_count=$((run_count + 1))
    job_id=$(printf 'run-%03d' "$run_count")
    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$fixture" "$want" "$stdout_spec" "$stderr_spec" "$stdin_spec" \
        "$runtime_gap_host" "$runtime_gap_issue" "$runtime_gap_stderr" \
        > "$POOL_JOBS_DIR/$job_id.row"
    printf '%s|1\n' "$job_id" >> "$POOL_QUEUE"
done < "$TEST_MANIFEST"

printf 'pipe-001|1\n' >> "$POOL_QUEUE"

check_count=0
CHECK_ROWS="$WORKDIR/check-rows.psv"
CHECK_PROVIDER_PATHS="$WORKDIR/check-provider-paths.psv"
: > "$CHECK_ROWS"
: > "$CHECK_PROVIDER_PATHS"

# White-box family fixtures need the stdlib provider (#8733). The other
# fixtures run from copies to check the ordinary external consumer route.
stdlib_fixture_needs_source_provider() {
    grep -q '^(module stdlib\.' "$1"
}

while IFS='|' read -r fixture want stderr_snippet extra; do
    case "$fixture" in
        '' | \#*) continue ;;
    esac

    if [ -z "$want" ] || [ -z "$stderr_snippet" ]; then
        echo "FAIL: malformed stdlib check manifest row: $fixture" >&2
        exit 1
    fi

    case "$want" in
        pass) ;;
        fail)
            if [ "$stderr_snippet" = "-" ]; then
                echo "FAIL: failing stdlib check fixture needs a diagnostic: $fixture" >&2
                exit 1
            fi
            ;;
        *)
            echo "FAIL: stdlib check status must be pass or fail: $fixture" >&2
            exit 1
            ;;
    esac

    case "${extra:-}" in
        '') ;;
        *)
            echo "FAIL: malformed stdlib check manifest row has too many fields: $fixture" >&2
            exit 1
            ;;
    esac

    case "$fixture" in
        stdlib/tests/*.tl) ;;
        *)
            echo "FAIL: stdlib check fixture must live under stdlib/tests/: $fixture" >&2
            exit 1
            ;;
    esac

    if [ ! -f "$fixture" ]; then
        echo "FAIL: stdlib check fixture is missing: $fixture" >&2
        exit 1
    fi

    check_count=$((check_count + 1))
    if stdlib_fixture_needs_source_provider "$fixture"; then
        printf '%s|%s\n' "$fixture" "$(stdlib_host_path "$ROOT/$fixture")" >> "$CHECK_PROVIDER_PATHS"
    fi
    printf '%s|%s|%s\n' "$fixture" "$want" "$stderr_snippet" >> "$CHECK_ROWS"
done < "$CHECK_MANIFEST"

STDLIB_CHECK_CHUNK_SIZE=48
check_batch_count=0
if [ "$check_count" -gt 0 ]; then
    CHECK_COPIES_ROOT="$RUN_ROOT/check-copies"
    mkdir -p "$CHECK_COPIES_ROOT/stdlib"
    cp -R "$ROOT/stdlib/tests" "$CHECK_COPIES_ROOT/stdlib/tests"
    CHECK_COPIES_HOST=$(stdlib_host_path "$CHECK_COPIES_ROOT")
    check_batch_count=$(awk -F '|' \
        -v chunk_size="$STDLIB_CHECK_CHUNK_SIZE" \
        -v jobs_dir="$POOL_JOBS_DIR" \
        -v queue_file="$POOL_QUEUE" \
        -v copies_host="$CHECK_COPIES_HOST" \
        -v provider_paths="$CHECK_PROVIDER_PATHS" '
        BEGIN {
            while ((getline < provider_paths) > 0) source_paths[$1] = $2
            close(provider_paths)
        }
        {
            if (in_chunk == 0 || in_chunk >= chunk_size) {
                if (cur_rows != "") {
                    close(cur_rows)
                    close(cur_list)
                }
                batch_idx++
                job_id = sprintf("chk-batch-%03d", batch_idx)
                cur_rows = jobs_dir "/" job_id ".rows"
                cur_list = jobs_dir "/" job_id ".list"
                print job_id "|1" >> queue_file
                in_chunk = 0
            }
            print $0 > cur_rows
            print ($1 in source_paths ? source_paths[$1] : copies_host "/" $1) > cur_list
            in_chunk++
        }
        END {
            if (cur_rows != "") {
                close(cur_rows)
                close(cur_list)
            }
            close(queue_file)
            print batch_idx + 0
        }
    ' "$CHECK_ROWS")
fi

run_stdlib_runnable_job() {
    _job=$1
    _job_out="$POOL_JOBS_DIR/$_job.stdout"
    _job_err="$POOL_JOBS_DIR/$_job.stderr"
    IFS='|' read -r fixture want stdout_spec stderr_spec stdin_spec \
        runtime_gap_host runtime_gap_issue runtime_gap_stderr < "$POOL_JOBS_DIR/$_job.row"

    case_id=$(printf '%s' "$fixture" | sed 's#/#_#g;s#\.tl$##')
    _job_dir="$RUN_ROOT/$_job"
    if stdlib_fixture_needs_source_provider "$fixture"; then
        source_path="$ROOT/$fixture"
        mkdir -p "$_job_dir"
    else
        source_path="$_job_dir/$fixture"
        mkdir -p "$(dirname "$source_path")"
        cp "$fixture" "$source_path"
    fi

    stem="$_job_dir/$case_id"
    stdout="$stem.stdout"
    stderr="$stem.stderr"
    stdin="$stem.stdin"
    if ! materialize_stream "$fixture" stdin "$stdin_spec" "$stdin" >> "$_job_out" 2>> "$_job_err"; then
        return 1
    fi

    set --
    if gate_stdlib_needs_test_cfg "$fixture"; then
        set -- --no-prebuilt-stdlib --cfg test
    fi
    echo "[stdlib] building+running $fixture (--stdlib-root${*:+ $*})" >> "$_job_out"
    stdlib_build_run "$source_path" "$stem" "$stdin" "$@" >> "$_job_out" 2>> "$_job_err"

    if [ "$build_status" -ne 0 ]; then
        {
            echo "FAIL: $fixture failed to build"
            sed 's/^/  /' "$stem.build.err" || true
        } >> "$_job_err"
        return 1
    fi

    if [ "$got" -ne "$want" ]; then
        {
            echo "FAIL: $fixture expected exit $want, got $got"
            show_streams "$stdout" "$stderr"
        } >> "$_job_err" 2>&1
        return 1
    fi

    compare_stream "$fixture" stdout "$stdout_spec" "$stdout" "$stdout" "$stderr" >> "$_job_out" 2>> "$_job_err" || return 1
    compare_stream "$fixture" stderr "$stderr_spec" "$stderr" "$stdout" "$stderr" >> "$_job_out" 2>> "$_job_err" || return 1
    if [ -n "$runtime_gap_issue" ] && stdlib_runtime_gap_applies "$runtime_gap_host" "$HOST_OS"; then
        echo "[stdlib] NOTE: $fixture passed with known runtime gap marker $runtime_gap_issue; remove the requires-runtime-gap marker" >> "$_job_err"
    fi
    return 0
}

run_stdlib_pipe_job() {
    _job=$1
    _job_out="$POOL_JOBS_DIR/$_job.stdout"
    _job_err="$POOL_JOBS_DIR/$_job.stderr"
    fixture=stdlib/tests/io_stdio_pipe_short_read.tl
    _job_dir="$RUN_ROOT/$_job"
    copied="$_job_dir/$fixture"
    stem="$_job_dir/stdlib_tests_io_stdio_pipe_short_read.pipe"
    stdout="$stem.stdout"
    stderr="$stem.stderr"

    mkdir -p "$(dirname "$copied")"
    cp "$fixture" "$copied"

    echo "[stdlib] building+running $fixture through native pipe (--stdlib-root)" >> "$_job_out"
    stdlib_build_fixture "$copied" "$stem" >> "$_job_out" 2>> "$_job_err"
    if [ "$build_status" -ne 0 ]; then
        {
            echo "FAIL: $fixture pipe regression failed to build"
            sed 's/^/  /' "$stem.build.err" || true
        } >> "$_job_err"
        return 1
    fi

    set +e
    dd if=/dev/zero bs=4096 count=512 2>/dev/null |
        tr '\000' x |
        (
            stdlib_restore_fixture_tool_env
            "$stem$NL_BIN_EXT" > "$stdout" 2> "$stderr"
        )
    got=$?
    set -e

    if [ "$got" -ne 42 ]; then
        {
            echo "FAIL: $fixture pipe regression expected exit 42, got $got"
            show_streams "$stdout" "$stderr"
        } >> "$_job_err" 2>&1
        return 1
    fi
    compare_stream "$fixture pipe regression" stdout "-" "$stdout" "$stdout" "$stderr" >> "$_job_out" 2>> "$_job_err" || return 1
    compare_stream "$fixture pipe regression" stderr "-" "$stderr" "$stdout" "$stderr" >> "$_job_out" 2>> "$_job_err" || return 1
    return 0
}

run_stdlib_check_batch_job() {
    _job=$1
    _job_out="$POOL_JOBS_DIR/$_job.stdout"
    _job_err="$POOL_JOBS_DIR/$_job.stderr"
    _rows="$POOL_JOBS_DIR/$_job.rows"
    _list="$POOL_JOBS_DIR/$_job.list"
    _list_host=$(stdlib_host_path "$_list")
    _job_dir="$RUN_ROOT/$_job"
    mkdir -p "$_job_dir"
    _batch_out="$_job_dir/batch.stdout"
    _batch_err="$_job_dir/batch.stderr"

    set +e
    "$COMPILER" check --batch "$_list_host" \
        --target "$NL_BOOTSTRAP_TARGET" \
        --stdlib-root "$ROOT/stdlib" \
        < /dev/null > "$_batch_out" 2> "$_batch_err"
    _rc=$?
    set -e

    if [ "$_rc" -ne 0 ] || [ -s "$_batch_err" ]; then
        {
            echo "FAIL: stdlib check batch $_job failed (exit $_rc)"
            show_streams "$_batch_out" "$_batch_err"
        } >> "$_job_err" 2>&1
        return 1
    fi

    if ! awk -v rows_file="$_rows" -v batch_file="$_batch_out" -v out_log="$_job_out" -v job_id="$_job" '
        function show_entry_streams(out_n, err_n,    k) {
            if (out_n > 0) {
                print "stdout:" > "/dev/stderr"
                for (k = 1; k <= out_n; k++) print "  " out_buf[k] > "/dev/stderr"
            }
            if (err_n > 0) {
                print "stderr:" > "/dev/stderr"
                for (k = 1; k <= err_n; k++) print "  " err_buf[k] > "/dev/stderr"
            }
        }
        BEGIN {
            total = 0
            while ((getline rline < rows_file) > 0) {
                sub(/\r$/, "", rline)
                n = split(rline, f, "|")
                if (n < 3) {
                    print "FAIL: malformed check batch row in " job_id > "/dev/stderr"
                    failed = 1
                    exit 1
                }
                m_fix[total] = f[1]
                m_want[total] = f[2]
                snip = f[3]
                for (j = 4; j <= n; j++) snip = snip "|" f[j]
                m_snip[total] = snip
                total++
            }
            close(rows_file)
            if (total == 0) {
                print "FAIL: empty check batch in " job_id > "/dev/stderr"
                failed = 1
                exit 1
            }
            failed = 0
            for (i = 0; i < total; i++) {
                if ((getline hdr < batch_file) <= 0) {
                    print "FAIL: " job_id " truncated before entry " i " (" m_fix[i] ")" > "/dev/stderr"
                    failed = 1
                    exit 1
                }
                sub(/\r$/, "", hdr)
                if (hdr !~ /^CHECK_BATCH_ENTRY\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|/) {
                    print "FAIL: " job_id " malformed batch header at entry " i ": " hdr > "/dev/stderr"
                    failed = 1
                    exit 1
                }
                split(hdr, hf, "|")
                if ((hf[2] + 0) != i) {
                    print "FAIL: " job_id " entry index mismatch: expected " i ", got " hf[2] > "/dev/stderr"
                    failed = 1
                    exit 1
                }
                code = hf[3] + 0
                out_n = hf[4] + 0
                err_n = hf[5] + 0
                delete out_buf
                delete err_buf
                for (k = 1; k <= out_n; k++) {
                    if ((getline line < batch_file) <= 0) {
                        print "FAIL: " m_fix[i] " truncated batch stdout" > "/dev/stderr"
                        failed = 1
                        exit 1
                    }
                    sub(/\r$/, "", line)
                    out_buf[k] = line
                }
                for (k = 1; k <= err_n; k++) {
                    if ((getline line < batch_file) <= 0) {
                        print "FAIL: " m_fix[i] " truncated batch stderr" > "/dev/stderr"
                        failed = 1
                        exit 1
                    }
                    sub(/\r$/, "", line)
                    err_buf[k] = line
                }
                print "[stdlib] checking " m_fix[i] " (--stdlib-root)" >> out_log
                if (m_want[i] == "pass") {
                    if (code != 0) {
                        print "FAIL: " m_fix[i] " expected check success, got exit " code > "/dev/stderr"
                        show_entry_streams(out_n, err_n)
                        failed = 1
                        exit 1
                    }
                } else {
                    if (code == 0) {
                        print "FAIL: " m_fix[i] " expected check failure, got success" > "/dev/stderr"
                        show_entry_streams(out_n, err_n)
                        failed = 1
                        exit 1
                    }
                    matched = 0
                    for (k = 1; k <= err_n; k++) {
                        if (index(err_buf[k], m_snip[i]) > 0) {
                            matched = 1
                            break
                        }
                    }
                    if (!matched) {
                        print "FAIL: " m_fix[i] " stderr did not contain expected diagnostic" > "/dev/stderr"
                        print "expected substring: " m_snip[i] > "/dev/stderr"
                        show_entry_streams(out_n, err_n)
                        failed = 1
                        exit 1
                    }
                }
            }
            if ((getline end_hdr < batch_file) <= 0) {
                print "FAIL: " job_id " missing CHECK_BATCH_END trailer" > "/dev/stderr"
                failed = 1
                exit 1
            }
            sub(/\r$/, "", end_hdr)
            if (end_hdr != ("CHECK_BATCH_END|" total)) {
                print "FAIL: " job_id " bad CHECK_BATCH_END trailer: " end_hdr > "/dev/stderr"
                failed = 1
                exit 1
            }
            if ((getline extra_line < batch_file) > 0) {
                print "FAIL: " job_id " unexpected trailing batch output: " extra_line > "/dev/stderr"
                failed = 1
                exit 1
            }
            close(batch_file)
            close(out_log)
        }
        END {
            if (failed) exit 1
        }
    ' 2>> "$_job_err"; then
        return 1
    fi

    _batch_checked=$(wc -l < "$_rows" | tr -d ' ')
    printf '%s\n' "$_batch_checked" > "$POOL_JOBS_DIR/$_job.checked"
    return 0
}

bounded_pool_run_job() {
    _bp_job=$1
    : > "$POOL_JOBS_DIR/$_bp_job.stdout"
    : > "$POOL_JOBS_DIR/$_bp_job.stderr"
    _job_rc=0
    case "$_bp_job" in
        run-*) run_stdlib_runnable_job "$_bp_job" || _job_rc=$? ;;
        pipe-001) run_stdlib_pipe_job "$_bp_job" || _job_rc=$? ;;
        chk-batch-*) run_stdlib_check_batch_job "$_bp_job" || _job_rc=$? ;;
        *)
            echo "FAIL: unknown stdlib pool job: $_bp_job" >> "$POOL_JOBS_DIR/$_bp_job.stderr"
            _job_rc=1
            ;;
    esac
    printf '%s\n' "$_job_rc" > "$POOL_JOBS_DIR/$_bp_job.status"
    return "$_job_rc"
}

echo "[stdlib] running $run_count runnable fixture(s), 1 pipe regression, and $check_count check fixture(s) in $check_batch_count batch(es) with $STDLIB_WORKERS worker(s)"
bounded_pool_init "$POOL_DIR" "$STDLIB_WORKERS" "$POOL_QUEUE" || exit 1
bounded_pool_start "$POOL_DIR" "$STDLIB_WORKERS"
pool_status=0
bounded_pool_join "$POOL_DIR" || pool_status=$?

passed=0
replay_idx=0
while [ "$replay_idx" -lt "$run_count" ]; do
    replay_idx=$((replay_idx + 1))
    job_id=$(printf 'run-%03d' "$replay_idx")
    [ ! -s "$POOL_JOBS_DIR/$job_id.stdout" ] || cat "$POOL_JOBS_DIR/$job_id.stdout"
    [ ! -s "$POOL_JOBS_DIR/$job_id.stderr" ] || cat "$POOL_JOBS_DIR/$job_id.stderr" >&2
    if [ -f "$POOL_JOBS_DIR/$job_id.status" ]; then
        read -r _rc < "$POOL_JOBS_DIR/$job_id.status"
        [ "$_rc" -eq 0 ] || exit 1
        passed=$((passed + 1))
    fi
done

pipe_regressions=0
[ ! -s "$POOL_JOBS_DIR/pipe-001.stdout" ] || cat "$POOL_JOBS_DIR/pipe-001.stdout"
[ ! -s "$POOL_JOBS_DIR/pipe-001.stderr" ] || cat "$POOL_JOBS_DIR/pipe-001.stderr" >&2
if [ -f "$POOL_JOBS_DIR/pipe-001.status" ]; then
    read -r _rc < "$POOL_JOBS_DIR/pipe-001.status"
    [ "$_rc" -eq 0 ] || exit 1
    pipe_regressions=1
fi

checked=0
replay_idx=0
while [ "$replay_idx" -lt "$check_batch_count" ]; do
    replay_idx=$((replay_idx + 1))
    job_id=$(printf 'chk-batch-%03d' "$replay_idx")
    [ ! -s "$POOL_JOBS_DIR/$job_id.stdout" ] || cat "$POOL_JOBS_DIR/$job_id.stdout"
    [ ! -s "$POOL_JOBS_DIR/$job_id.stderr" ] || cat "$POOL_JOBS_DIR/$job_id.stderr" >&2
    if [ -f "$POOL_JOBS_DIR/$job_id.status" ]; then
        read -r _rc < "$POOL_JOBS_DIR/$job_id.status"
        [ "$_rc" -eq 0 ] || exit 1
        if [ ! -f "$POOL_JOBS_DIR/$job_id.checked" ]; then
            echo "FAIL: stdlib check batch $job_id left no checked count" >&2
            exit 1
        fi
        read -r _batch_checked < "$POOL_JOBS_DIR/$job_id.checked"
        checked=$((checked + _batch_checked))
    fi
done

if [ "$pool_status" -ne 0 ] || [ "$passed" -ne "$run_count" ] || [ "$pipe_regressions" -ne 1 ] || [ "$checked" -ne "$check_count" ]; then
    echo "FAIL: stdlib worker pool did not complete all fixtures ($passed/$run_count runnable, $pipe_regressions/1 pipe, $checked/$check_count check)" >&2
    exit 1
fi

module_count=$(wc -l < "$EXPECTED" | tr -d ' ')

echo "stdlib verification passed for $module_count module(s), $passed runnable fixture(s), $checked check fixture(s), $pipe_regressions pipe regression(s)"
