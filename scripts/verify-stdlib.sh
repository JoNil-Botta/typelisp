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

# Linux verifies through GNU as and ld. Windows verifies through the TypeLisp
# COFF assembler and the host COFF linker.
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
if [ "$HOST_OS" = windows ]; then
    TYPELISP_BIN="$COMPILER" "$ROOT/scripts/verify-process-runtime-windows.sh"
fi
TYPELISP_BIN="$COMPILER" "$ROOT/scripts/verify-ssh-openssh-loopback.sh"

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
crypto_aes256_ctr.tl
crypto_bcrypt_pbkdf.tl
crypto_curve25519_field.tl
crypto_x25519.tl
crypto_ecdsa.tl
crypto_ed25519.tl
crypto_ghash_core.tl
crypto_hkdf_sha256.tl
crypto_hmac_sha256.tl
crypto_known_hosts_hmac_sha1.tl
crypto_operation_poll.tl
crypto_p256.tl
crypto_p256_ecdh.tl
crypto_p256_secret.tl
crypto_p384.tl
crypto_prime_curve.tl
crypto_rsa_core.tl
crypto_rsa_arith.tl
crypto_rsa_private.tl
crypto_rsa_sign.tl
crypto_rsa_verify.tl
crypto_random.tl
crypto_secret.tl
crypto_stack_scrub.tl
crypto_sha1_git.tl
crypto_sha256.tl
crypto_sha512.tl
generated/idna_unicode12_data.tl
git_checkout_unicode17.tl
git_checkout_unicode17_data.tl
idna_unicode12.tl
dense_list.tl
debug.tl
debug_unordered.tl
git_checkout_unicode_key.tl
io_core.tl
io.tl
io_caller_result.tl
iterator.tl
env.tl
eq.tl
cpu.tl
fs.tl
fs_rooted.tl
fs_rooted_linux.tl
fs_rooted_windows.tl
format.tl
format_writer_core.tl
ffi.tl
hash.tl
hashmap.tl
leb128.tl
net/dns/wire.tl
net/http_auth.tl
net/http_auth_wire.tl
net/http_body_decode.tl
net/http_body_encode.tl
net/http_body_source.tl
net/http_client.tl
net/http_collect.tl
net/http_connector.tl
net/http_exchange.tl
net/http_head_codec.tl
net/http_origin_auth.tl
net/http_pool.tl
net/http_redirect.tl
net/http_redirect_chain.tl
net/http_trailer.tl
net/http_trailer_policy.tl
net/http_types.tl
net/idna_nfc.tl
net/idna_punycode.tl
net/idna_rules.tl
net/ip.tl
net/dns_name.tl
net/connect.tl
net/resolver.tl
net/resolver_config/adapters_windows.tl
net/resolver_config.tl
net/resolver_config_linux.tl
net/resolver_linux.tl
net/resolver_cache.tl
net/resolver_config_windows.tl
net/resolver_hosts_windows.tl
net/resolver_iphelper_windows.tl
net/resolver_policy.tl
net/resolver_query.tl
net/resolver_socket.tl
net/resolver_windows.tl
net/tls_client.tl
net/tls_client_hello.tl
net/tls_client_keys.tl
net/tls_client_verify.tl
net/tls_stream.tl
net/tls_transcript.tl
net/tls_wire.tl
tls_record.tl
tls_schedule.tl
net/url.tl
net_idna.tl
net_idna_x509.tl
net_windows.tl
net_windows_socket.tl
net_windows_tcp.tl
net_windows_udp.tl
net_windows_winsock.tl
ssh_private_key_format.tl
ssh_private_key.tl
ssh_aes128_gcm.tl
ssh_auth_policy.tl
ssh_channel_bodies.tl
ssh_client.tl
ssh_client_transport.tl
ssh_codec.tl
ssh_credentials.tl
ssh_agent.tl
ssh_exec.tl
ssh_extensions.tl
ssh_kex.tl
ssh_kex_exchange.tl
ssh_key_blob.tl
ssh_key_login.tl
ssh_known_hosts.tl
ssh_known_hosts_hash.tl
ssh_known_hosts_parse.tl
ssh_message_fields.tl
ssh_proposal.tl
ssh_session.tl
ssh_sources.tl
ssh_transport.tl
ssh_transport_policy.tl
ssh_userauth_client.tl
ssh_userauth.tl
ssh_wire_core.tl
json.tl
local_ipc.tl
local_ipc_fake.tl
local_ipc_linux.tl
local_ipc_slots.tl
local_ipc_windows.tl
net.tl
net_fake.tl
net_linux.tl
net_linux_core.tl
net_linux_sys.tl
math.tl
msvc.tl
option.tl
pem.tl
process.tl
process_borrowed.tl
process_harness.tl
process_harness_record.tl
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
soa.tl
vector.tl
x509.tl
x509_path.tl
x509_time.tl
x509_trust.tl
x509_trust_linux.tl
x509_trust_system.tl
x509_trust_windows.tl
x509_trust_windows_host.tl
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
stdlib/tests/x509_trust_api.tl|42|-|-|-
stdlib/tests/x509_path_api.tl|42|-|-|-
stdlib/tests/deflate_api.tl|42|-|-|-
stdlib/tests/zlib_api.tl|42|-|-|-
stdlib/tests/crypto_prime_curve_api.tl|42|-|-|-
stdlib/tests/crypto_ecdsa_api.tl|42|-|-|-
stdlib/tests/crypto_ed25519_api.tl|42|-|-|-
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
stdlib/tests/format_debug_unordered.tl|42|-|-|-
stdlib/tests/format_debug_unordered_unloaded.tl|42|-|-|-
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
stdlib/tests/net_tls_stream_api.tl|42|-|-|-
stdlib/tests/net_tls_wire_encode_reject.tl|134|-|printf:tl: array index out of bounds\n|-
stdlib/tests/net_url_api.tl|42|-|-|-
stdlib/tests/ssh_private_key_format_api.tl|42|-|-|-
stdlib/tests/ssh_private_key_format_bounds.tl|42|-|-|-
stdlib/tests/ssh_private_key_api.tl|42|-|-|-
stdlib/tests/ssh_aes128_gcm_api.tl|42|-|-|-
stdlib/tests/ssh_aes128_gcm_profile.tl|42|-|-|-
stdlib/tests/ssh_auth_policy_api.tl|42|-|-|-
stdlib/tests/ssh_auth_policy_reference.tl|42|-|-|-
stdlib/tests/ssh_codec_api.tl|42|-|-|-
stdlib/tests/ssh_credentials_api.tl|42|-|-|-
stdlib/tests/ssh_transport_policy_api.tl|42|-|-|-
stdlib/tests/ssh_transport_api.tl|42|-|-|-
stdlib/tests/ssh_kex_exchange_api.tl|42|-|-|-
stdlib/tests/ssh_userauth_client_api.tl|42|-|-|-
stdlib/tests/ssh_exec_api.tl|42|-|-|-
stdlib/tests/ssh_client_transport_api.tl|42|-|-|-
stdlib/tests/ssh_client_api.tl|42|-|-|-
stdlib/tests/ssh_known_hosts_api.tl|42|-|-|-
stdlib/tests/ssh_known_hosts_hash_inline.tl|42|-|-|-
stdlib/tests/ssh_known_hosts_parse_api.tl|42|-|-|-
stdlib/tests/ssh_session_api.tl|42|-|-|-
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
stdlib/tests/ssh_credentials_backend_fixture.tl|pass|-
stdlib/tests/ssh_agent_api.tl|pass|-
stdlib/tests/arena_policy_escape_string.tl|fail|cannot escape with-arena 'inner'
stdlib/tests/arena_policy_escape_text_buf.tl|fail|cannot escape with-arena 'inner'
stdlib/tests/comptime_api.tl|pass|-
stdlib/tests/concurrency_registry_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/concurrency_registry_test_helpers_reject.tl|fail|unbound name registry.concurrency-test-close-ok
stdlib/tests/sync_channel_faults_inline.tl|pass|-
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
stdlib/tests/crypto_hkdf_sha256_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_27_stdlibZ2ecrypto_hkdf_sha25613_HkdfSha256Prk at clone.deep
stdlib/tests/crypto_hkdf_sha256_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_hmac_sha256_storage_reject.tl|fail|opaque type
stdlib/tests/crypto_hmac_sha256_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_hmac_sha256_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_27_stdlibZ2ecrypto_hmac_sha25615_HmacSha256State at clone.deep
stdlib/tests/crypto_hmac_sha256_secret_tag_reject.tl|fail|type mismatch
stdlib/tests/net_tls_transcript_construct_reject.tl|fail|opaque type
stdlib/tests/net_tls_transcript_project_reject.tl|fail|opaque type
stdlib/tests/net_tls_transcript_escape_reject.tl|fail|region-tagged value cannot escape with-arena
stdlib/tests/crypto_aes_core_inline.tl|pass|-
stdlib/tests/crypto_aes128_gcm_support.tl|pass|-
stdlib/tests/crypto_aes128_gcm_inline.tl|pass|-
stdlib/tests/crypto_aes128_gcm_kat_inline.tl|pass|-
stdlib/tests/crypto_aes128_gcm_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_26_stdlibZ2ecrypto_aes128_gcm6_GcmKey at clone.deep
stdlib/tests/crypto_aes128_gcm_format_reject.tl|fail|format: unsupported nominal type
stdlib/tests/crypto_aes128_gcm_key_reuse_reject.tl|fail|use of moved value `key`
stdlib/tests/crypto_aes128_gcm_tag_reject.tl|fail|argument 5 type mismatch
stdlib/tests/crypto_aes128_gcm_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_ghash_unsafe_reject.tl|fail|requires unsafe context
stdlib/tests/crypto_aes_fips_inline.tl|pass|-
stdlib/tests/crypto_aes_kat_inline.tl|pass|-
stdlib/tests/crypto_aes_lifecycle_inline.tl|pass|-
stdlib/tests/ssh_kex_exchange_inline.tl|pass|-
stdlib/tests/ssh_client_transport_inline.tl|pass|-
stdlib/tests/ssh_client_inline.tl|pass|-
stdlib/tests/ssh_sources_inline.tl|pass|-
stdlib/tests/ssh_sources_home.tl|pass|-
stdlib/tests/crypto_aes_work_inline.tl|pass|-
stdlib/tests/crypto_aes_key_reuse_reject.tl|fail|use of moved value `key`
stdlib/tests/crypto_aes_variant_reject.tl|fail|argument 1 type mismatch
stdlib/tests/crypto_aes_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_24_stdlibZ2ecrypto_aes_core14_Aes128Schedule at clone.deep
stdlib/tests/crypto_aes_format_reject.tl|fail|format: unsupported nominal type Aes256Schedule defined in module stdlib.crypto_aes_core
stdlib/tests/crypto_aes_raw_reject.tl|fail|cannot hold by value the opaque type stdlib.crypto_secret/SecretStorage
stdlib/tests/crypto_aes_rounds_reject.tl|fail|encrypt-checked! requires unsafe context
stdlib/tests/crypto_aes_composed_reject.tl|fail|encrypt-composed-128! requires unsafe context
stdlib/tests/crypto_aes256_ctr_inline.tl|pass|-
stdlib/tests/crypto_bcrypt_pbkdf_inline.tl|pass|-
stdlib/tests/crypto_p256_ecdh_inline.tl|pass|-
stdlib/tests/net_tls_client_inline.tl|pass|-
stdlib/tests/crypto_aes256_ctr_clone_reject.tl|fail|CtrResult at clone.deep
stdlib/tests/crypto_aes256_ctr_key_reuse_reject.tl|fail|use of moved value `key`
stdlib/tests/crypto_aes256_ctr_plaintext_read_reject.tl|fail|cannot hold by value the opaque type stdlib.crypto_secret/SecretStorage
stdlib/tests/crypto_aes256_ctr_unsafe_reject.tl|fail|ctr/increment-counter! requires unsafe context
stdlib/tests/crypto_known_hosts_hmac_sha1_inline.tl|pass|-
stdlib/tests/crypto_known_hosts_hmac_sha1_seam_reject.tl|fail|unbound name hashed.test-message-matches
stdlib/tests/crypto_known_hosts_hmac_sha1_unsafe_reject.tl|fail|hashed/evaluate-pointer requires unsafe context
stdlib/tests/crypto_secret_inline.tl|pass|-
stdlib/tests/ssh_private_key_format/borrow_reject.tl|fail|cannot move borrowed place
stdlib/tests/ssh_aes128_gcm_equality.tl|pass|-
stdlib/tests/ssh_aes128_gcm/wrong_role.tl|fail|type mismatch
stdlib/tests/ssh_aes128_gcm/clone.tl|fail|gen-clone: unsupported cleanup-owning type
stdlib/tests/ssh_aes128_gcm/moved.tl|fail|use of moved value
stdlib/tests/ssh_aes128_gcm/iv.tl|fail|opaque
stdlib/tests/ssh_aes128_gcm/structural_eq_seal.tl|fail|needs its canonical owner hook eq-ssh-seal-state
stdlib/tests/ssh_aes128_gcm/structural_eq_open.tl|fail|needs its canonical owner hook eq-ssh-open-state
stdlib/tests/ssh_aes128_gcm/borrow.tl|fail|cannot move borrowed place
stdlib/tests/crypto_secret_unsafe_accessor_reject.tl|fail|crypto_secret/fixed-read-pointer requires unsafe context
stdlib/tests/crypto_secret_storage_read_reject.tl|fail|cannot hold by value the opaque type stdlib.crypto_secret/SecretStorage
stdlib/tests/crypto_secret_clone_reject.tl|fail|gen-clone: unsupported cleanup-owning type struct_22_stdlibZ2ecrypto_secret11_SecretFixed at clone.deep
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
stdlib/tests/local_ipc_windows_api.tl|pass|-
stdlib/tests/format_nonliteral_template_reject.tl|fail|format: template must be a string literal
stdlib/tests/format_println_nonliteral_template_reject.tl|fail|format: template must be a string literal
stdlib/tests/format_eprintln_nonliteral_template_reject.tl|fail|format: template must be a string literal
stdlib/tests/format_writeln_nonliteral_template_reject.tl|fail|format: template must be a string literal
stdlib/tests/format_writeln_missing_writer_reject.tl|fail|macro call has too few arguments
stdlib/tests/format_bare_capture_reject.tl|fail|format: bare '_' is not a captured identifier
stdlib/tests/format_duplicate_named_reject.tl|fail|format: duplicate named argument name
stdlib/tests/format_debug_nominal_reject.tl|fail|format: Debug is not implemented for nominal type
stdlib/tests/format_debug_unordered_reject.tl|fail|format: Debug is not implemented for nominal type stdlib.hashmap.generated.i64.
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
stdlib/tests/format_debug_box_reject.tl|fail|format: Debug is not implemented for type tuple_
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
stdlib/tests/queue_cleanup_element_reject.tl|fail|queue.deque: cleanup-owning element type struct_0_19_QueueCleanupElement is unsupported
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
        literal:* | printf:* | host-line:*)
            _expected_inline="$_actual.expected"
            materialize_stream "$_case" "$_kind" "$_spec" "$_expected_inline" || return 1
            if ! cmp -s "$_expected_inline" "$_actual"; then
                case "$_spec" in
                    literal:*) _expectation="inline literal" ;;
                    printf:*) _expectation="inline printf" ;;
                    host-line:*) _expectation="host-line" ;;
                esac
                echo "FAIL: $_case $_kind differed from $_expectation expectation" >&2
                show_streams "$_stdout" "$_stderr"
                return 1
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

# Every fixture executable runs in the process-tree containment of
# scripts/run-memory-bounded.sh, so a hang fails that fixture after
# STDLIB_FIXTURE_TIMEOUT_SECONDS and ends every process it started instead of
# holding the job until its own timeout. The capture script keeps the
# wrapper's diagnostics out of the compared streams and records the
# executable's exit status; no status means the containment ended the run.
STDLIB_FIXTURE_TIMEOUT_SECONDS=${TYPELISP_STDLIB_FIXTURE_TIMEOUT_SECONDS:-300}
STDLIB_FIXTURE_LIMIT_MIB=${TYPELISP_STDLIB_FIXTURE_LIMIT_MIB:-4096}
for _bound in "$STDLIB_FIXTURE_TIMEOUT_SECONDS" "$STDLIB_FIXTURE_LIMIT_MIB"; do
    case "$_bound" in
        '' | *[!0-9]* | 0*)
            echo "invalid TYPELISP_STDLIB_FIXTURE_TIMEOUT_SECONDS/TYPELISP_STDLIB_FIXTURE_LIMIT_MIB: $_bound (expected a positive integer)" >&2
            exit 2
            ;;
    esac
done
STDLIB_FIXTURE_CAPTURE="$WORKDIR/fixture-capture.sh"
cat > "$STDLIB_FIXTURE_CAPTURE" <<'EOF'
# fixture-capture.sh EXE STDIN STDOUT STDERR STATUS [pipe]
# With `pipe` EXE reads STDIN through a pipe instead of the file itself.
status=0
if [ "${6:-}" = pipe ]; then
    cat "$2" | "$1" > "$3" 2> "$4" || status=$?
else
    "$1" < "$2" > "$3" 2> "$4" || status=$?
fi
echo "$status" > "$5"
EOF

# A Windows runnable shard sends all of its fixtures through one
# run-bounded-batch.ps1 request, one single-phase unit per fixture, instead of
# starting PowerShell and compiling its Job Object helper once per fixture.
if [ "$HOST_OS" = windows ]; then
    if command -v powershell.exe >/dev/null 2>&1; then
        STDLIB_WIN_PS=powershell.exe
    elif command -v pwsh >/dev/null 2>&1; then
        STDLIB_WIN_PS=pwsh
    else
        echo "stdlib fixture Job Object batch runner requires PowerShell" >&2
        exit 2
    fi
    _stdlib_sh=$(command -v sh)
    case "$_stdlib_sh" in
        *.exe) ;;
        *) _stdlib_sh=$_stdlib_sh.exe ;;
    esac
    STDLIB_WIN_SH=$(stdlib_host_path "$_stdlib_sh")
    STDLIB_WIN_BATCH_PS1=$(stdlib_host_path "$ROOT/scripts/run-bounded-batch.ps1")
    STDLIB_FIXTURE_CAPTURE_HOST=$(stdlib_host_path "$STDLIB_FIXTURE_CAPTURE")
fi

# stdlib_fixture_completed LABEL STEM STDOUT STDERR
# Succeeds when the bounded run of STEM's executable recorded its exit status
# in STEM.status. Otherwise reports, from the STEM.bounded report, the timeout
# or containment failure, then the captured streams.
stdlib_fixture_completed() {
    [ -s "$2.status" ] && return 0
    _bounded_reason=
    [ ! -f "$2.bounded" ] || _bounded_reason=$(sed -n 's/^reason=//p' "$2.bounded")
    if [ "$_bounded_reason" = timeout ]; then
        echo "FAIL: $1 timed out after ${STDLIB_FIXTURE_TIMEOUT_SECONDS}s; terminated its process tree" >&2
    else
        echo "FAIL: $1 did not complete under its bounded run (reason ${_bounded_reason:-unreported}, cap $STDLIB_FIXTURE_LIMIT_MIB MiB)" >&2
        [ ! -s "$2.bounded.err" ] || sed 's/^/  /' "$2.bounded.err" >&2
    fi
    show_streams "$3" "$4"
    return 1
}

# stdlib_run_fixture_bounded LABEL EXE STDIN STDOUT STDERR STEM [pipe]
# Runs EXE under run-memory-bounded.sh and leaves its exit status in
# STEM.status; fails as stdlib_fixture_completed does when EXE did not
# complete. The capture script opens STDIN itself (through a pipe with
# `pipe`): the wrapper's sampler starts its workload as an asynchronous list,
# which a POSIX sh such as dash gives /dev/null as stdin.
stdlib_run_fixture_bounded() {
    rm -f "$6.status"
    "$ROOT/scripts/run-memory-bounded.sh" --limit-mib "$STDLIB_FIXTURE_LIMIT_MIB" \
        --timeout-seconds "$STDLIB_FIXTURE_TIMEOUT_SECONDS" --report "$6.bounded" -- \
        sh "$STDLIB_FIXTURE_CAPTURE" "$2" "$3" "$4" "$5" "$6.status" ${7:+"$7"} \
        < /dev/null 2> "$6.bounded.err" || true
    stdlib_fixture_completed "$1" "$6" "$4" "$5"
}

# stdlib_run_fixtures_windows_batch SHARD READY
# Runs every job of READY (runnable shard rows) in one run-bounded-batch.ps1
# request, each job in its own Job Object with the fixture cap and timeout.
# Leaves RUN_ROOT/JOB.status and the JOB.bounded report for each job.
stdlib_run_fixtures_windows_batch() {
    _wb_request="$POOL_JOBS_DIR/$1.bounded-batch"
    _wb_units=0
    while IFS='|' read -r _wb_job _wb_rest; do
        rm -f "$RUN_ROOT/$_wb_job.status" "$RUN_ROOT/$_wb_job.bounded"
        _wb_units=$((_wb_units + 1))
    done < "$2"
    {
        printf 'tlbb1\0%s\0' "$_wb_units"
        while IFS='|' read -r _wb_job _wb_rest; do
            _wb_stem="$RUN_ROOT_HOST/$_wb_job"
            printf '1\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0' \
                "$_wb_job" "$STDLIB_FIXTURE_LIMIT_MIB" "$STDLIB_FIXTURE_TIMEOUT_SECONDS" 0 "" \
                "$_wb_stem.bounded.out" "$_wb_stem.bounded.err" "$_wb_stem.bounded" \
                "$STDLIB_ROOT_HOST" "$STDLIB_WIN_SH" 6
            printf '%s\0%s\0%s\0%s\0%s\0%s\0' \
                "$STDLIB_FIXTURE_CAPTURE_HOST" "$_wb_stem$NL_BIN_EXT" "$_wb_stem.stdin" \
                "$_wb_stem.stdout" "$_wb_stem.stderr" "$_wb_stem.status"
        done < "$2"
    } > "$_wb_request" || return 1
    if ! "$STDLIB_WIN_PS" -NoProfile -ExecutionPolicy Bypass -File "$STDLIB_WIN_BATCH_PS1" \
        -RequestPath "$(stdlib_host_path "$_wb_request")" -Workers 1 \
        > "$_wb_request.stdout" 2> "$_wb_request.stderr"; then
        echo "FAIL: stdlib bounded batch $1 failed" >&2
        sed 's/^/  /' "$_wb_request.stderr" >&2 || true
        return 1
    fi
}

RUN_ROOT="$WORKDIR/run"
POOL_DIR="$WORKDIR/pool"
POOL_JOBS_DIR="$WORKDIR/pool-jobs"
POOL_QUEUE="$WORKDIR/pool.queue"
mkdir -p "$RUN_ROOT" "$POOL_JOBS_DIR"
: > "$POOL_QUEUE"

# Keep native path conversion and toolchain discovery outside the fixture loop.
configure_toolchain
STDLIB_ROOT_HOST=$(stdlib_host_path "$ROOT")
RUN_ROOT_HOST=$(stdlib_host_path "$RUN_ROOT")
POOL_JOBS_HOST=$(stdlib_host_path "$POOL_JOBS_DIR")
STDLIB_TARGET_CFG=$(native_target_cfg_args)
STDLIB_LINK_ARCHIVE=
STDLIB_FORCE_ARCHIVE=0
if [ "${TYPELISP_SYSROOT:-}" != none ]; then
    if [ -n "${TYPELISP_NATIVE_LINK_STDLIB_ARCHIVE:-}" ] && [ -f "$TYPELISP_NATIVE_LINK_STDLIB_ARCHIVE" ]; then
        STDLIB_LINK_ARCHIVE=$TYPELISP_NATIVE_LINK_STDLIB_ARCHIVE
        STDLIB_FORCE_ARCHIVE=1
    else
        STDLIB_LINK_ARCHIVE=$(native_link_resolve_stdlib_archive)
    fi
    if [ "$HOST_OS" = windows ] && [ -n "$STDLIB_LINK_ARCHIVE" ]; then
        STDLIB_LINK_ARCHIVE=$(stdlib_host_path "$STDLIB_LINK_ARCHIVE")
    fi
fi

# Classify both manifests in one pass using the original module-declaration
# pattern. A file that cannot be read must fail fixture planning.
PROVIDER_PATHS="$WORKDIR/source-provider-paths.txt"
awk -F '|' '
    /^[[:space:]]*#/ || $0 == "" { next }
    {
        while ((rc = (getline line < $1)) > 0) {
            if (line ~ /^\(module stdlib\./) {
                print $1
                break
            }
        }
        close($1)
        if (rc < 0) {
            print "FAIL: cannot read stdlib fixture: " $1 > "/dev/stderr"
            exit 1
        }
    }
' "$TEST_MANIFEST" "$CHECK_MANIFEST" > "$PROVIDER_PATHS"
provider_paths=''
while IFS= read -r fixture; do
    provider_paths="$provider_paths|$fixture|"
done < "$PROVIDER_PATHS"

stdlib_fixture_needs_source_provider() {
    case "$provider_paths" in
        *"|$1|"*) return 0 ;;
        *) return 1 ;;
    esac
}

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

# Round-robin the common flags across the workers. Fault-injection fixtures
# share a separate source-stdlib batch with the test cfg enabled.
run_count=0
run_shards=0
set --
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
    if gate_stdlib_needs_test_cfg "$fixture"; then
        shard=run-test
    else
        shard=run-$((run_shards % STDLIB_WORKERS + 1))
        run_shards=$((run_shards + 1))
    fi
    if [ ! -f "$POOL_JOBS_DIR/$shard.list" ]; then
        printf '%s|1\n' "$shard" >> "$POOL_QUEUE"
    fi
    job="fixture-$run_count"
    if stdlib_fixture_needs_source_provider "$fixture"; then
        source_path="$STDLIB_ROOT_HOST/$fixture"
    else
        set -- "$@" "$RUN_ROOT/copy-$job/${fixture%/*}"
        source_path="$RUN_ROOT_HOST/copy-$job/$fixture"
    fi
    printf '%s|%s/%s.s\n' "$source_path" "$RUN_ROOT_HOST" "$job" >> "$POOL_JOBS_DIR/$shard.list"
    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
        "$job" "$fixture" "$want" "$stdout_spec" "$stderr_spec" "$stdin_spec" \
        "$runtime_gap_host" "$runtime_gap_issue" >> "$POOL_JOBS_DIR/$shard.rows"
done < "$TEST_MANIFEST"

[ "$#" -eq 0 ] || mkdir -p "$@"

printf 'pipe-001|1\n' >> "$POOL_QUEUE"

check_count=0
CHECK_ROWS="$WORKDIR/check-rows.psv"
CHECK_PROVIDER_PATHS="$WORKDIR/check-provider-paths.psv"
: > "$CHECK_ROWS"
: > "$CHECK_PROVIDER_PATHS"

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
        printf '%s|%s\n' "$fixture" "$STDLIB_ROOT_HOST/$fixture" >> "$CHECK_PROVIDER_PATHS"
    fi
    printf '%s|%s|%s\n' "$fixture" "$want" "$stderr_snippet" >> "$CHECK_ROWS"
done < "$CHECK_MANIFEST"

STDLIB_CHECK_CHUNK_SIZE=48
check_batch_count=0
if [ "$check_count" -gt 0 ]; then
    CHECK_COPIES_ROOT="$RUN_ROOT/check-copies"
    mkdir -p "$CHECK_COPIES_ROOT/stdlib"
    cp -R "$ROOT/stdlib/tests" "$CHECK_COPIES_ROOT/stdlib/tests"
    CHECK_COPIES_HOST="$RUN_ROOT_HOST/check-copies"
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

# Link and run each fixture in its own process, with the same native toolchain
# and byte comparisons used for a standalone compile.
stdlib_prepare_runnable_fixture() {
    stem="$RUN_ROOT/$job"
    if ! materialize_stream "$fixture" stdin "$stdin_spec" "$stem.stdin"; then
        return 1
    fi
    if ! stdlib_link_fixture "$fixture" "$job" "$entry" "$archive" > "$stem.build.out" 2> "$stem.build.err"; then
        echo "FAIL: $fixture failed to build" >&2
        sed 's/^/  /' "$stem.build.err" >&2 || true
        return 1
    fi
}

# Compare a completed bounded run (stdlib_fixture_completed) of the current
# row's executable against the row's exit code and streams.
stdlib_check_runnable_fixture() {
    stem="$RUN_ROOT/$job"
    stdout="$stem.stdout"
    stderr="$stem.stderr"
    read -r got < "$stem.status"

    if [ "$got" -ne "$want" ]; then
        echo "FAIL: $fixture expected exit $want, got $got" >&2
        show_streams "$stdout" "$stderr"
        return 1
    fi

    compare_stream "$fixture" stdout "$stdout_spec" "$stdout" "$stdout" "$stderr" || return 1
    compare_stream "$fixture" stderr "$stderr_spec" "$stderr" "$stdout" "$stderr" || return 1
    if [ -n "$runtime_gap_issue" ] && stdlib_runtime_gap_applies "$runtime_gap_host" "$HOST_OS"; then
        echo "[stdlib] NOTE: $fixture passed with known runtime gap marker $runtime_gap_issue; remove the requires-runtime-gap marker" >&2
    fi
}

# Do the archive/entry scan for the whole shard, keeping the native link helper
# policies. A Windows shard only needs to scan when it can use an archive.
stdlib_scan_link_inputs() {
    awk -F '|' \
        -v root="$RUN_ROOT" -v host="$HOST_OS" \
        -v find_archive="$1" -v force_archive="$STDLIB_FORCE_ARCHIVE" \
        -v reference="$NL_STDLIB_ARCHIVE_REFERENCE" '
        {
            asm = root "/" $1 ".s"
            primary_entry = legacy_entry = 0
            has_runtime = references_runtime = 0
            rc = 0
            if (host == "linux" || (find_archive && !force_archive)) {
                while ((rc = (getline line < asm)) > 0) {
                    if (line == "_tl_start:") {
                        primary_entry = 1
                        if (!find_archive || force_archive) break
                    } else if (line == "_start:") legacy_entry = 1
                    if (line == "tl_oom_abort:") has_runtime = 1
                    if (line ~ reference) references_runtime = 1
                }
                close(asm)
            }
            if (rc < 0) exit 1
            entry = (legacy_entry && !primary_entry) ? "_start" : "_tl_start"
            print $1 "|" entry "|" (force_archive || (references_runtime && !has_runtime))
        }
    ' "$2"
}

stdlib_link_fixture() {
    _link_fixture=$1
    _link_job=$2
    _link_entry=$3
    _link_archive=$4
    _link_stem="$RUN_ROOT/$_link_job"
    _link_obj="$_link_stem.$NL_OBJ_EXT"
    _link_bin="$_link_stem$NL_BIN_EXT"
    if [ "$HOST_OS" = windows ]; then
        _link_host_stem="$RUN_ROOT_HOST/$_link_job"
        assemble_compiler_output "$COMPILER" "$_link_fixture" \
            "$_link_host_stem.s" "$_link_host_stem.$NL_OBJ_EXT" || return $?
        _link_manifest=$(native_link_windows_manifest "$_link_obj") || return $?
        link_native_object_windows "$_link_fixture" "$_link_host_stem.$NL_OBJ_EXT" \
            "$_link_host_stem$NL_BIN_EXT" "$_link_archive" "$_link_manifest"
    else
        assemble_linux_assembly "$_link_fixture" "$_link_stem.s" "$_link_obj" || return $?
        link_native_object "$_link_fixture" "$_link_obj" "$_link_bin" "$_link_entry" "$_link_archive"
    fi
}

run_stdlib_runnable_batch() {
    _run_batch=$1
    _run_rows="$POOL_JOBS_DIR/$_run_batch.rows"
    _run_err="$POOL_JOBS_DIR/$_run_batch.compile.stderr"
    _run_links="$POOL_JOBS_DIR/$_run_batch.links"
    set --
    if [ "$_run_batch" = run-test ]; then
        set -- --no-prebuilt-stdlib --cfg test
    fi
    while IFS='|' read -r job fixture _rest; do
        if ! stdlib_fixture_needs_source_provider "$fixture"; then
            cp "$fixture" "$RUN_ROOT/copy-$job/$fixture" || return 1
        fi
    done < "$_run_rows"

    if ! "$COMPILER" compile --batch "$POOL_JOBS_HOST/$_run_batch.list" \
        --target "$NL_BOOTSTRAP_TARGET" $STDLIB_TARGET_CFG \
        --stdlib-root "$STDLIB_ROOT_HOST/stdlib" "$@" \
        < /dev/null > "$POOL_JOBS_DIR/$_run_batch.compile.stdout" 2> "$_run_err"; then
        _run_failed_fixture=
        while IFS='|' read -r job fixture _rest; do
            if [ ! -s "$RUN_ROOT/$job.s" ]; then
                _run_failed_fixture=$fixture
                break
            fi
        done < "$_run_rows"
        if [ -n "$_run_failed_fixture" ]; then
            echo "FAIL: $_run_failed_fixture failed to build" >&2
        else
            echo "FAIL: stdlib compile batch $_run_batch failed" >&2
        fi
        sed 's/^/  /' "$_run_err" >&2 || true
        return 1
    fi
    while IFS='|' read -r job fixture _rest; do
        if [ ! -s "$RUN_ROOT/$job.s" ]; then
            echo "FAIL: $fixture failed to build" >&2
            echo "  compile batch produced no assembly" >&2
            sed 's/^/  /' "$_run_err" >&2 || true
            return 1
        fi
    done < "$_run_rows"
    stdlib_scan_link_inputs "${STDLIB_LINK_ARCHIVE:+1}" "$_run_rows" > "$_run_links" || return 1

    _run_passed=0
    _run_failed=0
    _run_ready="$POOL_JOBS_DIR/$_run_batch.ready"
    : > "$_run_ready"
    while IFS='|' read -r job fixture want stdout_spec stderr_spec stdin_spec runtime_gap_host runtime_gap_issue; do
        IFS='|' read -r _link_row entry use_archive <&3 || return 1
        [ "$_link_row" = "$job" ] || return 1
        archive=
        [ "$use_archive" = 0 ] || archive=$STDLIB_LINK_ARCHIVE
        echo "[stdlib] building+running $fixture (--stdlib-root${*:+ $*})"
        if ! stdlib_prepare_runnable_fixture; then
            _run_failed=1
        elif [ "$HOST_OS" = windows ]; then
            printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
                "$job" "$fixture" "$want" "$stdout_spec" "$stderr_spec" "$stdin_spec" \
                "$runtime_gap_host" "$runtime_gap_issue" >> "$_run_ready"
        elif stdlib_run_fixture_bounded "$fixture" "$stem$NL_BIN_EXT" "$stem.stdin" \
            "$stem.stdout" "$stem.stderr" "$stem" &&
            stdlib_check_runnable_fixture; then
            _run_passed=$((_run_passed + 1))
        else
            _run_failed=1
        fi
    done < "$_run_rows" 3< "$_run_links"
    if [ -s "$_run_ready" ]; then
        stdlib_run_fixtures_windows_batch "$_run_batch" "$_run_ready" || return 1
        while IFS='|' read -r job fixture want stdout_spec stderr_spec stdin_spec runtime_gap_host runtime_gap_issue; do
            stem="$RUN_ROOT/$job"
            if stdlib_fixture_completed "$fixture" "$stem" "$stem.stdout" "$stem.stderr" &&
                stdlib_check_runnable_fixture; then
                _run_passed=$((_run_passed + 1))
            else
                _run_failed=1
            fi
        done < "$_run_ready"
    fi
    printf '%s\n' "$_run_passed" > "$POOL_JOBS_DIR/$_run_batch.passed" || return 1
    return "$_run_failed"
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
    if ! {
        "$COMPILER" compile "$copied" --target "$NL_BOOTSTRAP_TARGET" $STDLIB_TARGET_CFG \
            --stdlib-root "$ROOT/stdlib" -o "$stem.s" &&
        assemble_and_link "$COMPILER" "$copied" "$stem.s" "$stem.$NL_OBJ_EXT" "$stem$NL_BIN_EXT"
    } > "$stem.build.out" 2> "$stem.build.err"; then
        {
            echo "FAIL: $fixture pipe regression failed to build"
            sed 's/^/  /' "$stem.build.err" || true
        } >> "$_job_err"
        return 1
    fi

    dd if=/dev/zero bs=4096 count=512 2>/dev/null | tr '\000' x > "$stem.stdin"
    if ! stdlib_run_fixture_bounded "$fixture pipe regression" "$stem$NL_BIN_EXT" \
        "$stem.stdin" "$stdout" "$stderr" "$stem" pipe 2>> "$_job_err"; then
        return 1
    fi
    read -r got < "$stem.status"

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
    _list_host="$POOL_JOBS_HOST/$_job.list"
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
        run-*)
            run_stdlib_runnable_batch "$_bp_job" \
                >> "$POOL_JOBS_DIR/$_bp_job.stdout" 2>> "$POOL_JOBS_DIR/$_bp_job.stderr" || _job_rc=$?
            ;;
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
while IFS='|' read -r job_id _cap; do
    case "$job_id" in run-*) ;; *) continue ;; esac
    [ ! -s "$POOL_JOBS_DIR/$job_id.stdout" ] || cat "$POOL_JOBS_DIR/$job_id.stdout"
    [ ! -s "$POOL_JOBS_DIR/$job_id.stderr" ] || cat "$POOL_JOBS_DIR/$job_id.stderr" >&2
    if [ -f "$POOL_JOBS_DIR/$job_id.status" ]; then
        read -r _rc < "$POOL_JOBS_DIR/$job_id.status"
        [ "$_rc" -eq 0 ] || exit 1
        read -r _batch_passed < "$POOL_JOBS_DIR/$job_id.passed"
        passed=$((passed + _batch_passed))
    fi
done < "$POOL_QUEUE"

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
