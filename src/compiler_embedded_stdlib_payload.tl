;; Explicit compressed source inputs for the embedded stdlib payload.
(import compiler_embedded_stdlib_payload_dictionary as dictionary)

(include-str-lzss payload-arena "../stdlib/arena.tl")

(include-str-lzss payload-atomic "../stdlib/atomic.tl")

(include-str-lzss payload-args "../stdlib/args.tl")

(include-str-lzss payload-base64 "../stdlib/base64.tl")

(include-str-lzss payload-byte-buf "../stdlib/byte_buf.tl")

(include-str-lzss payload-byte-buf-core "../stdlib/byte_buf_core.tl")

(include-str-lzss payload-byte-le "../stdlib/byte_le.tl")

(include-str-lzss payload-byte-reader "../stdlib/byte_reader.tl")

(include-str-lzss payload-clone "../stdlib/clone.tl")

(include-str-lzss payload-cpu "../stdlib/cpu.tl")

(include-str-lzss payload-checked-size "../stdlib/checked_size.tl")

(include-str-lzss payload-comptime "../stdlib/comptime.tl")

(include-str-lzss payload-compress-adler32 "../stdlib/compress/adler32.tl")

(include-str-lzss payload-compress-deflate "../stdlib/compress/deflate.tl")

(include-str-lzss payload-compress-zlib "../stdlib/compress/zlib.tl")

(include-str-lzss
  payload-concurrency-registry
  "../stdlib/concurrency_registry.tl")

(include-str-lzss payload-core-macros "../stdlib/core_macros.tl")

(include-str-lzss payload-crypto-aes-core "../stdlib/crypto_aes_core.tl")

(include-str-lzss payload-crypto-hkdf-sha256 "../stdlib/crypto_hkdf_sha256.tl")

(include-str-lzss payload-crypto-hmac-sha256 "../stdlib/crypto_hmac_sha256.tl")

(include-str-lzss payload-crypto-secret "../stdlib/crypto_secret.tl")

(include-str-lzss payload-crypto-stack-scrub "../stdlib/crypto_stack_scrub.tl")

(include-str-lzss payload-crypto-sha1-git "../stdlib/crypto_sha1_git.tl")

(include-str-lzss payload-crypto-sha256 "../stdlib/crypto_sha256.tl")

(include-str-lzss payload-crypto-sha512 "../stdlib/crypto_sha512.tl")

(include-str-lzss payload-dense-list "../stdlib/dense_list.tl")

(include-str-lzss payload-env "../stdlib/env.tl")

(include-str-lzss payload-eq "../stdlib/eq.tl")

(include-str-lzss payload-ffi "../stdlib/ffi.tl")

(include-str-lzss payload-fs "../stdlib/fs.tl")

(include-str-lzss payload-format "../stdlib/format.tl")

(include-str-lzss payload-format-writer-core "../stdlib/format_writer_core.tl")

(include-str-lzss payload-hash "../stdlib/hash.tl")

(include-str-lzss payload-hashmap "../stdlib/hashmap.tl")

(include-str-lzss payload-local-ipc "../stdlib/local_ipc.tl")

(include-str-lzss payload-net "../stdlib/net.tl")

(include-str-lzss payload-net-dns-wire "../stdlib/net/dns/wire.tl")

(include-str-lzss
  payload-net-http-head-codec
  "../stdlib/net/http_head_codec.tl")

(include-str-lzss payload-net-http-trailer "../stdlib/net/http_trailer.tl")

(include-str-lzss
  payload-net-http-trailer-policy
  "../stdlib/net/http_trailer_policy.tl")

(include-str-lzss payload-net-http-types "../stdlib/net/http_types.tl")

(include-str-lzss payload-net-ip "../stdlib/net/ip.tl")

(include-str-lzss payload-net-dns-name "../stdlib/net/dns_name.tl")

(include-str-lzss
  payload-net-resolver-config
  "../stdlib/net/resolver_config.tl")

(include-str-lzss
  payload-net-resolver-config-linux
  "../stdlib/net/resolver_config_linux.tl")

(include-str-lzss payload-net-tls-wire "../stdlib/net/tls_wire.tl")

(include-str-lzss payload-net-tls-transcript "../stdlib/net/tls_transcript.tl")

(include-str-lzss payload-io-core "../stdlib/io_core.tl")

(include-str-lzss payload-io "../stdlib/io.tl")

(include-str-lzss payload-iterator "../stdlib/iterator.tl")

(include-str-lzss payload-json "../stdlib/json.tl")

(include-str-lzss payload-math "../stdlib/math.tl")

(include-str-lzss payload-msvc "../stdlib/msvc.tl")

(include-str-lzss payload-process "../stdlib/process.tl")

(include-str-lzss payload-process-borrowed "../stdlib/process_borrowed.tl")

(include-str-lzss payload-process-runtime "../stdlib/process_runtime.tl")

(include-str-lzss payload-profile "../stdlib/profile.tl")

(include-str-lzss payload-queue "../stdlib/queue.tl")

(include-str-lzss payload-random "../stdlib/random.tl")

(include-str-lzss payload-result "../stdlib/result.tl")

(include-str-lzss payload-runtime "../stdlib/runtime.tl")

(include-str-lzss payload-serialize "../stdlib/serialize.tl")

(include-str-lzss payload-sort "../stdlib/sort.tl")

(include-str-lzss payload-sync "../stdlib/sync.tl")

(include-str-lzss payload-string "../stdlib/string.tl")

(include-str-lzss payload-string-utf8 "../stdlib/string_utf8.tl")

(include-str-lzss payload-str-cat "../stdlib/str_cat.tl")

(include-str-lzss payload-str-cat-runtime "../stdlib/str_cat_runtime.tl")

(include-str-lzss payload-test "../stdlib/test.tl")

(include-str-lzss payload-thread "../stdlib/thread.tl")

(include-str-lzss payload-time "../stdlib/time.tl")

(include-str-lzss payload-text-buf "../stdlib/text_buf.tl")

(include-str-lzss payload-text-buf-borrowed "../stdlib/text_buf_borrowed.tl")

(include-str-lzss payload-text-buf-family "../stdlib/text_buf_family.tl")

(include-str-lzss payload-vector "../stdlib/vector.tl")

(include-str-lzss payload-io-caller-result "../stdlib/io_caller_result.tl")

(include-str-lzss payload-option "../stdlib/option.tl")

(include-str-lzss payload-set "../stdlib/set.tl")

(include-str-lzss
  payload-string-caller-result
  "../stdlib/string_caller_result.tl")

(include-str-lzss payload-asn1-der "../stdlib/asn1_der.tl")

(include-str-lzss payload-pem "../stdlib/pem.tl")

(include-str-lzss payload-x509-time "../stdlib/x509_time.tl")

(include-str-lzss payload-x509 "../stdlib/x509.tl")

(include-str-lzss payload-leb128 "../stdlib/leb128.tl")

(include-str-lzss payload-fs-rooted "../stdlib/fs_rooted.tl")

(include-str-lzss payload-fs-rooted-linux "../stdlib/fs_rooted_linux.tl")

(include-str-lzss payload-fs-rooted-windows "../stdlib/fs_rooted_windows.tl")

(include-str-lzss payload-process-harness "../stdlib/process_harness.tl")

(include-str-lzss
  payload-process-harness-record
  "../stdlib/process_harness_record.tl")

(include-str-lzss payload-debug "../stdlib/debug.tl")

(include-str-lzss payload-debug-unordered "../stdlib/debug_unordered.tl")

(include-str-lzss payload-crypto-random "../stdlib/crypto_random.tl")

(include-str-lzss payload-local-ipc-slots "../stdlib/local_ipc_slots.tl")

(include-str-lzss payload-net-connect "../stdlib/net/connect.tl")

(include-str-lzss payload-net-http-auth "../stdlib/net/http_auth.tl")

(include-str-lzss payload-net-http-auth-wire "../stdlib/net/http_auth_wire.tl")

(include-str-lzss
  payload-net-http-body-decode
  "../stdlib/net/http_body_decode.tl")

(include-str-lzss
  payload-net-http-body-encode
  "../stdlib/net/http_body_encode.tl")

(include-str-lzss
  payload-net-http-body-source
  "../stdlib/net/http_body_source.tl")

(include-str-lzss payload-net-http-collect "../stdlib/net/http_collect.tl")

(include-str-lzss payload-net-http-connector "../stdlib/net/http_connector.tl")

(include-str-lzss payload-net-http-exchange "../stdlib/net/http_exchange.tl")

(include-str-lzss
  payload-net-http-origin-auth
  "../stdlib/net/http_origin_auth.tl")

(include-str-lzss payload-net-http-pool "../stdlib/net/http_pool.tl")

(include-str-lzss
  payload-net-http-redirect-chain
  "../stdlib/net/http_redirect_chain.tl")

(include-str-lzss payload-net-http-redirect "../stdlib/net/http_redirect.tl")

(include-str-lzss payload-net-linux-core "../stdlib/net_linux_core.tl")

(include-str-lzss payload-net-linux-sys "../stdlib/net_linux_sys.tl")

(include-str-lzss payload-net-linux "../stdlib/net_linux.tl")

(include-str-lzss payload-net-resolver-cache "../stdlib/net/resolver_cache.tl")

(include-str-lzss
  payload-net-resolver-config-adapters-windows
  "../stdlib/net/resolver_config/adapters_windows.tl")

(include-str-lzss
  payload-net-resolver-config-windows
  "../stdlib/net/resolver_config_windows.tl")

(include-str-lzss
  payload-net-resolver-hosts-windows
  "../stdlib/net/resolver_hosts_windows.tl")

(include-str-lzss
  payload-net-resolver-iphelper-windows
  "../stdlib/net/resolver_iphelper_windows.tl")

(include-str-lzss payload-net-resolver-linux "../stdlib/net/resolver_linux.tl")

(include-str-lzss
  payload-net-resolver-policy
  "../stdlib/net/resolver_policy.tl")

(include-str-lzss payload-net-resolver-query "../stdlib/net/resolver_query.tl")

(include-str-lzss
  payload-net-resolver-socket
  "../stdlib/net/resolver_socket.tl")

(include-str-lzss payload-net-resolver "../stdlib/net/resolver.tl")

(include-str-lzss
  payload-net-resolver-windows
  "../stdlib/net/resolver_windows.tl")

(include-str-lzss payload-net-url "../stdlib/net/url.tl")

(include-str-lzss payload-net-windows-socket "../stdlib/net_windows_socket.tl")

(include-str-lzss payload-net-windows-tcp "../stdlib/net_windows_tcp.tl")

(include-str-lzss payload-net-windows "../stdlib/net_windows.tl")

(include-str-lzss payload-net-windows-udp "../stdlib/net_windows_udp.tl")

(include-str-lzss
  payload-net-windows-winsock
  "../stdlib/net_windows_winsock.tl")

(include-str-lzss payload-crypto-aes256-ctr "../stdlib/crypto_aes256_ctr.tl")

(include-str-lzss
  payload-crypto-bcrypt-pbkdf
  "../stdlib/crypto_bcrypt_pbkdf.tl")

(include-str-lzss
  payload-crypto-known-hosts-hmac-sha1
  "../stdlib/crypto_known_hosts_hmac_sha1.tl")

(include-str-lzss
  payload-crypto-operation-poll
  "../stdlib/crypto_operation_poll.tl")

(include-str-lzss
  payload-ssh-known-hosts-parse
  "../stdlib/ssh_known_hosts_parse.tl")

(include-str-lzss payload-crypto-ghash-core "../stdlib/crypto_ghash_core.tl")

(include-str-lzss payload-crypto-aes128-gcm "../stdlib/crypto_aes128_gcm.tl")

(include-str-lzss payload-crypto-p256 "../stdlib/crypto_p256.tl")

(include-str-lzss payload-crypto-p256-secret "../stdlib/crypto_p256_secret.tl")

(include-str-lzss payload-crypto-p256-ecdh "../stdlib/crypto_p256_ecdh.tl")

(include-str-lzss payload-crypto-ecdsa "../stdlib/crypto_ecdsa.tl")

(include-str-lzss payload-crypto-rsa-core "../stdlib/crypto_rsa_core.tl")

(include-str-lzss payload-crypto-rsa-verify "../stdlib/crypto_rsa_verify.tl")

(include-str-lzss payload-x509-trust "../stdlib/x509_trust.tl")

(include-str-lzss payload-x509-path "../stdlib/x509_path.tl")

(include-str-lzss payload-tls-schedule "../stdlib/tls_schedule.tl")

(include-str-lzss payload-tls-record "../stdlib/tls_record.tl")

(include-str-lzss
  payload-net-tls-client-hello
  "../stdlib/net/tls_client_hello.tl")

(include-str-lzss
  payload-net-tls-client-keys
  "../stdlib/net/tls_client_keys.tl")

(include-str-lzss
  payload-net-tls-client-verify
  "../stdlib/net/tls_client_verify.tl")

(include-str-lzss payload-net-tls-client "../stdlib/net/tls_client.tl")

(include-str-lzss payload-net-http-client "../stdlib/net/http_client.tl")

(include-str-lzss payload-x509-trust-linux "../stdlib/x509_trust_linux.tl")

(include-str-lzss payload-soa "../stdlib/soa.tl")

(include-str-lzss payload-x509-trust-windows "../stdlib/x509_trust_windows.tl")

(include-str-lzss
  payload-x509-trust-windows-host
  "../stdlib/x509_trust_windows_host.tl")

(include-str-lzss
  payload-crypto-curve25519-field
  "../stdlib/crypto_curve25519_field.tl")

(include-str-lzss payload-crypto-ed25519 "../stdlib/crypto_ed25519.tl")

(include-str-lzss payload-crypto-x25519 "../stdlib/crypto_x25519.tl")

(include-str-lzss payload-x509-trust-system "../stdlib/x509_trust_system.tl")

(include-str-lzss payload-net-tls-stream "../stdlib/net/tls_stream.tl")

(include-str-lzss payload-crypto-p384 "../stdlib/crypto_p384.tl")

(include-str-lzss payload-crypto-prime-curve "../stdlib/crypto_prime_curve.tl")

(include-str-lzss
  payload-git-checkout-unicode17
  "../stdlib/git_checkout_unicode17.tl")

(include-str-lzss
  payload-git-checkout-unicode17-data
  "../stdlib/git_checkout_unicode17_data.tl")

(include-str-lzss
  payload-git-checkout-unicode-key
  "../stdlib/git_checkout_unicode_key.tl")

;; Embedded compressed buffers are immutable process-lifetime storage. The
;; query functions this defines in the caller hand `consume` a borrow of the
;; matched buffer, never a pointer read, so no caller's effect summary records a
;; write to a payload global. The table is split into chains of at most 16
;; arms: one body per group keeps the ownership graph of each small (one
;; 149-arm body exceeded it, and stage0's memory). Add a new module to the
;; last group; once it holds 16 arms, start a new group that the last one's
;; `_` arm calls. scripts/verify-embedded-stdlib-payload.sh rejects a group of
;; more than 16 arms. `consume` takes the buffer and the query; `missing`
;; answers a suffix outside the table.
(defmacro (compiler-embedded-stdlib-payload-define-query
  [consume : Expr]
  [query-type : Expr]
  [answer-type : Expr]
  [missing : Expr]) : Decls
  `(begin
    (define (compiler-embedded-stdlib-payload-query
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["arena.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-arena) query)]
        ["atomic.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-atomic) query)]
        ["args.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-args) query)]
        ["base64.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-base64) query)]
        ["byte_buf.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-byte-buf) query)]
        ["byte_buf_core.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-byte-buf-core)
            query)]
        ["byte_le.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-byte-le) query)]
        ["byte_reader.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-byte-reader)
            query)]
        ["clone.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-clone) query)]
        ["cpu.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-cpu) query)]
        ["checked_size.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-checked-size)
            query)]
        ["comptime.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-comptime) query)]
        ["compress/adler32.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-compress-adler32)
            query)]
        ["compress/deflate.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-compress-deflate)
            query)]
        ["compress/zlib.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-compress-zlib)
            query)]
        ["concurrency_registry.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-concurrency-registry)
            query)]
        [_ (compiler-embedded-stdlib-payload-query-1 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-1
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["core_macros.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-core-macros)
            query)]
        ["crypto_aes_core.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-aes-core)
            query)]
        ["crypto_hkdf_sha256.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-hkdf-sha256)
            query)]
        ["crypto_hmac_sha256.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-hmac-sha256)
            query)]
        ["crypto_secret.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-secret)
            query)]
        ["crypto_stack_scrub.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-stack-scrub)
            query)]
        ["crypto_sha1_git.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-sha1-git)
            query)]
        ["crypto_sha256.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-sha256)
            query)]
        ["crypto_sha512.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-sha512)
            query)]
        ["dense_list.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-dense-list)
            query)]
        ["env.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-env) query)]
        ["eq.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-eq) query)]
        ["ffi.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-ffi) query)]
        ["fs.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-fs) query)]
        ["fs_rooted.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-fs-rooted)
            query)]
        ["fs_rooted_linux.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-fs-rooted-linux)
            query)]
        [_ (compiler-embedded-stdlib-payload-query-2 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-2
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["fs_rooted_windows.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-fs-rooted-windows)
            query)]
        ["debug.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-debug) query)]
        ["debug_unordered.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-debug-unordered)
            query)]
        ["format.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-format) query)]
        ["format_writer_core.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-format-writer-core)
            query)]
        ["hash.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-hash) query)]
        ["hashmap.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-hashmap) query)]
        ["local_ipc.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-local-ipc)
            query)]
        ["net.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-net) query)]
        ["net/dns/wire.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-dns-wire)
            query)]
        ["net/http_head_codec.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-head-codec)
            query)]
        ["net/http_trailer.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-trailer)
            query)]
        ["net/http_trailer_policy.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-trailer-policy)
            query)]
        ["net/http_types.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-types)
            query)]
        ["net/ip.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-net-ip) query)]
        [_ (compiler-embedded-stdlib-payload-query-3 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-3
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["net/dns_name.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-dns-name)
            query)]
        ["net/resolver_config.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-resolver-config)
            query)]
        ["net/resolver_config_linux.tl"
          (,consume
            (&
              compiler_embedded_stdlib_payload.payload-net-resolver-config-linux)
            query)]
        ["net/tls_wire.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-tls-wire)
            query)]
        ["net/tls_transcript.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-tls-transcript)
            query)]
        ["io_core.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-io-core) query)]
        ["io.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-io) query)]
        ["iterator.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-iterator) query)]
        ["json.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-json) query)]
        ["math.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-math) query)]
        ["msvc.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-msvc) query)]
        ["process.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-process) query)]
        ["process_borrowed.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-process-borrowed)
            query)]
        ["process_runtime.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-process-runtime)
            query)]
        ["profile.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-profile) query)]
        ["queue.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-queue) query)]
        [_ (compiler-embedded-stdlib-payload-query-4 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-4
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["random.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-random) query)]
        ["result.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-result) query)]
        ["runtime.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-runtime) query)]
        ["serialize.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-serialize)
            query)]
        ["sort.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-sort) query)]
        ["sync.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-sync) query)]
        ["string.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-string) query)]
        ["string_utf8.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-string-utf8)
            query)]
        ["str_cat.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-str-cat) query)]
        ["str_cat_runtime.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-str-cat-runtime)
            query)]
        ["test.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-test) query)]
        ["thread.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-thread) query)]
        ["time.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-time) query)]
        ["text_buf.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-text-buf) query)]
        ["text_buf_borrowed.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-text-buf-borrowed)
            query)]
        ["text_buf_family.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-text-buf-family)
            query)]
        [_ (compiler-embedded-stdlib-payload-query-5 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-5
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["vector.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-vector) query)]
        ["io_caller_result.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-io-caller-result)
            query)]
        ["option.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-option) query)]
        ["set.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-set) query)]
        ["string_caller_result.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-string-caller-result)
            query)]
        ["asn1_der.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-asn1-der) query)]
        ["pem.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-pem) query)]
        ["x509_time.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-x509-time)
            query)]
        ["x509.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-x509) query)]
        ["leb128.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-leb128) query)]
        ["process_harness.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-process-harness)
            query)]
        ["process_harness_record.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-process-harness-record)
            query)]
        ["crypto_random.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-random)
            query)]
        ["local_ipc_slots.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-local-ipc-slots)
            query)]
        ["net/connect.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-connect)
            query)]
        ["net/http_auth.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-auth)
            query)]
        [_ (compiler-embedded-stdlib-payload-query-6 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-6
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["net/http_auth_wire.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-auth-wire)
            query)]
        ["net/http_body_decode.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-body-decode)
            query)]
        ["net/http_body_encode.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-body-encode)
            query)]
        ["net/http_body_source.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-body-source)
            query)]
        ["net/http_collect.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-collect)
            query)]
        ["net/http_connector.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-connector)
            query)]
        ["net/http_exchange.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-exchange)
            query)]
        ["net/http_origin_auth.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-origin-auth)
            query)]
        ["net/http_pool.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-pool)
            query)]
        ["net/http_redirect_chain.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-redirect-chain)
            query)]
        ["net/http_redirect.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-redirect)
            query)]
        ["net_linux_core.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-linux-core)
            query)]
        ["net_linux_sys.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-linux-sys)
            query)]
        ["net_linux.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-linux)
            query)]
        ["net/resolver_cache.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-resolver-cache)
            query)]
        ["net/resolver_config/adapters_windows.tl"
          (,consume
            (&
              compiler_embedded_stdlib_payload.payload-net-resolver-config-adapters-windows)
            query)]
        [_ (compiler-embedded-stdlib-payload-query-7 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-7
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["net/resolver_config_windows.tl"
          (,consume
            (&
              compiler_embedded_stdlib_payload.payload-net-resolver-config-windows)
            query)]
        ["net/resolver_hosts_windows.tl"
          (,consume
            (&
              compiler_embedded_stdlib_payload.payload-net-resolver-hosts-windows)
            query)]
        ["net/resolver_iphelper_windows.tl"
          (,consume
            (&
              compiler_embedded_stdlib_payload.payload-net-resolver-iphelper-windows)
            query)]
        ["net/resolver_linux.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-resolver-linux)
            query)]
        ["net/resolver_policy.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-resolver-policy)
            query)]
        ["net/resolver_query.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-resolver-query)
            query)]
        ["net/resolver_socket.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-resolver-socket)
            query)]
        ["net/resolver.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-resolver)
            query)]
        ["net/resolver_windows.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-resolver-windows)
            query)]
        ["net/url.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-net-url) query)]
        ["net_windows_socket.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-windows-socket)
            query)]
        ["net_windows_tcp.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-windows-tcp)
            query)]
        ["net_windows.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-windows)
            query)]
        ["net_windows_udp.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-windows-udp)
            query)]
        ["net_windows_winsock.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-windows-winsock)
            query)]
        ["crypto_aes256_ctr.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-aes256-ctr)
            query)]
        [_ (compiler-embedded-stdlib-payload-query-8 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-8
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["crypto_bcrypt_pbkdf.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-bcrypt-pbkdf)
            query)]
        ["crypto_known_hosts_hmac_sha1.tl"
          (,consume
            (&
              compiler_embedded_stdlib_payload.payload-crypto-known-hosts-hmac-sha1)
            query)]
        ["crypto_operation_poll.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-operation-poll)
            query)]
        ["ssh_known_hosts_parse.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-ssh-known-hosts-parse)
            query)]
        ["crypto_ghash_core.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-ghash-core)
            query)]
        ["crypto_aes128_gcm.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-aes128-gcm)
            query)]
        ["crypto_p256.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-p256)
            query)]
        ["crypto_p256_secret.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-p256-secret)
            query)]
        ["crypto_p256_ecdh.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-p256-ecdh)
            query)]
        ["crypto_ecdsa.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-ecdsa)
            query)]
        ["crypto_rsa_core.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-rsa-core)
            query)]
        ["crypto_rsa_verify.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-rsa-verify)
            query)]
        ["x509_trust.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-x509-trust)
            query)]
        ["x509_path.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-x509-path)
            query)]
        ["tls_schedule.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-tls-schedule)
            query)]
        ["tls_record.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-tls-record)
            query)]
        [_ (compiler-embedded-stdlib-payload-query-9 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-9
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["net/tls_client_hello.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-tls-client-hello)
            query)]
        ["net/tls_client_keys.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-tls-client-keys)
            query)]
        ["net/tls_client_verify.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-tls-client-verify)
            query)]
        ["net/tls_client.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-tls-client)
            query)]
        ["net/http_client.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-http-client)
            query)]
        ["x509_trust_linux.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-x509-trust-linux)
            query)]
        ["soa.tl"
          (,consume (& compiler_embedded_stdlib_payload.payload-soa) query)]
        ["x509_trust_windows.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-x509-trust-windows)
            query)]
        ["x509_trust_windows_host.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-x509-trust-windows-host)
            query)]
        ["crypto_curve25519_field.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-curve25519-field)
            query)]
        ["crypto_ed25519.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-ed25519)
            query)]
        ["crypto_x25519.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-x25519)
            query)]
        ["x509_trust_system.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-x509-trust-system)
            query)]
        ["net/tls_stream.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-net-tls-stream)
            query)]
        ["crypto_p384.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-p384)
            query)]
        ["crypto_prime_curve.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-crypto-prime-curve)
            query)]
        [_ (compiler-embedded-stdlib-payload-query-10 suffix query)]))
    (define (compiler-embedded-stdlib-payload-query-10
      [suffix : (& str)]
      [query : ,query-type]) : ,answer-type
      (match suffix
        ["git_checkout_unicode17.tl"
          (,consume
            (& compiler_embedded_stdlib_payload.payload-git-checkout-unicode17)
            query)]
        ["git_checkout_unicode17_data.tl"
          (,consume
            (&
              compiler_embedded_stdlib_payload.payload-git-checkout-unicode17-data)
            query)]
        ["git_checkout_unicode_key.tl"
          (,consume
            (&
              compiler_embedded_stdlib_payload.payload-git-checkout-unicode-key)
            query)]
        [_ ,missing]))))

;; Hand `consume` a borrow of the shared dictionary frame.
(defmacro (compiler-embedded-stdlib-payload-with-dictionary [consume : Expr]) : Expr
  `(,consume (& compiler_embedded_stdlib_payload_dictionary.payload-dictionary)))

(define (compiler-embedded-stdlib-payload-suffix-count) : i64
  162)

(define (compiler-embedded-stdlib-payload-suffix-at [index : i64]) : String
  (match index
    [0 "arena.tl"]
    [1 "atomic.tl"]
    [2 "args.tl"]
    [3 "base64.tl"]
    [4 "byte_buf.tl"]
    [5 "byte_buf_core.tl"]
    [6 "byte_le.tl"]
    [7 "byte_reader.tl"]
    [8 "clone.tl"]
    [9 "cpu.tl"]
    [10 "checked_size.tl"]
    [11 "comptime.tl"]
    [12 "compress/adler32.tl"]
    [13 "compress/deflate.tl"]
    [14 "compress/zlib.tl"]
    [15 "concurrency_registry.tl"]
    [16 "core_macros.tl"]
    [17 "crypto_aes_core.tl"]
    [18 "crypto_hkdf_sha256.tl"]
    [19 "crypto_hmac_sha256.tl"]
    [20 "crypto_secret.tl"]
    [21 "crypto_stack_scrub.tl"]
    [22 "crypto_sha1_git.tl"]
    [23 "crypto_sha256.tl"]
    [24 "crypto_sha512.tl"]
    [25 "dense_list.tl"]
    [26 "env.tl"]
    [27 "eq.tl"]
    [28 "ffi.tl"]
    [29 "fs.tl"]
    [30 "format.tl"]
    [31 "format_writer_core.tl"]
    [32 "hash.tl"]
    [33 "hashmap.tl"]
    [34 "local_ipc.tl"]
    [35 "net.tl"]
    [36 "net/dns/wire.tl"]
    [37 "net/http_head_codec.tl"]
    [38 "net/http_trailer.tl"]
    [39 "net/http_trailer_policy.tl"]
    [40 "net/http_types.tl"]
    [41 "net/ip.tl"]
    [42 "net/dns_name.tl"]
    [43 "net/resolver_config.tl"]
    [44 "net/resolver_config_linux.tl"]
    [45 "net/tls_wire.tl"]
    [46 "net/tls_transcript.tl"]
    [47 "io_core.tl"]
    [48 "io.tl"]
    [49 "iterator.tl"]
    [50 "json.tl"]
    [51 "math.tl"]
    [52 "msvc.tl"]
    [53 "process.tl"]
    [54 "process_borrowed.tl"]
    [55 "process_runtime.tl"]
    [56 "profile.tl"]
    [57 "queue.tl"]
    [58 "random.tl"]
    [59 "result.tl"]
    [60 "runtime.tl"]
    [61 "serialize.tl"]
    [62 "sort.tl"]
    [63 "sync.tl"]
    [64 "string.tl"]
    [65 "string_utf8.tl"]
    [66 "str_cat.tl"]
    [67 "str_cat_runtime.tl"]
    [68 "test.tl"]
    [69 "thread.tl"]
    [70 "time.tl"]
    [71 "text_buf.tl"]
    [72 "text_buf_borrowed.tl"]
    [73 "text_buf_family.tl"]
    [74 "vector.tl"]
    [75 "io_caller_result.tl"]
    [76 "option.tl"]
    [77 "set.tl"]
    [78 "string_caller_result.tl"]
    [79 "asn1_der.tl"]
    [80 "pem.tl"]
    [81 "x509_time.tl"]
    [82 "x509.tl"]
    [83 "leb128.tl"]
    [84 "fs_rooted.tl"]
    [85 "fs_rooted_linux.tl"]
    [86 "fs_rooted_windows.tl"]
    [87 "process_harness.tl"]
    [88 "process_harness_record.tl"]
    [89 "debug.tl"]
    [90 "debug_unordered.tl"]
    [91 "crypto_random.tl"]
    [92 "local_ipc_slots.tl"]
    [93 "net/connect.tl"]
    [94 "net/http_auth.tl"]
    [95 "net/http_auth_wire.tl"]
    [96 "net/http_body_decode.tl"]
    [97 "net/http_body_encode.tl"]
    [98 "net/http_body_source.tl"]
    [99 "net/http_collect.tl"]
    [100 "net/http_connector.tl"]
    [101 "net/http_exchange.tl"]
    [102 "net/http_origin_auth.tl"]
    [103 "net/http_pool.tl"]
    [104 "net/http_redirect_chain.tl"]
    [105 "net/http_redirect.tl"]
    [106 "net_linux_core.tl"]
    [107 "net_linux_sys.tl"]
    [108 "net_linux.tl"]
    [109 "net/resolver_cache.tl"]
    [110 "net/resolver_config/adapters_windows.tl"]
    [111 "net/resolver_config_windows.tl"]
    [112 "net/resolver_hosts_windows.tl"]
    [113 "net/resolver_iphelper_windows.tl"]
    [114 "net/resolver_linux.tl"]
    [115 "net/resolver_policy.tl"]
    [116 "net/resolver_query.tl"]
    [117 "net/resolver_socket.tl"]
    [118 "net/resolver.tl"]
    [119 "net/resolver_windows.tl"]
    [120 "net/url.tl"]
    [121 "net_windows_socket.tl"]
    [122 "net_windows_tcp.tl"]
    [123 "net_windows.tl"]
    [124 "net_windows_udp.tl"]
    [125 "net_windows_winsock.tl"]
    [126 "crypto_aes256_ctr.tl"]
    [127 "crypto_bcrypt_pbkdf.tl"]
    [128 "crypto_known_hosts_hmac_sha1.tl"]
    [129 "crypto_operation_poll.tl"]
    [130 "ssh_known_hosts_parse.tl"]
    [131 "crypto_ghash_core.tl"]
    [132 "crypto_aes128_gcm.tl"]
    [133 "crypto_p256.tl"]
    [134 "crypto_p256_secret.tl"]
    [135 "crypto_p256_ecdh.tl"]
    [136 "crypto_ecdsa.tl"]
    [137 "crypto_rsa_core.tl"]
    [138 "crypto_rsa_verify.tl"]
    [139 "x509_trust.tl"]
    [140 "x509_path.tl"]
    [141 "tls_schedule.tl"]
    [142 "tls_record.tl"]
    [143 "net/tls_client_hello.tl"]
    [144 "net/tls_client_keys.tl"]
    [145 "net/tls_client_verify.tl"]
    [146 "net/tls_client.tl"]
    [147 "net/http_client.tl"]
    [148 "x509_trust_linux.tl"]
    [149 "soa.tl"]
    [150 "x509_trust_windows.tl"]
    [151 "x509_trust_windows_host.tl"]
    [152 "crypto_curve25519_field.tl"]
    [153 "crypto_ed25519.tl"]
    [154 "crypto_x25519.tl"]
    [155 "x509_trust_system.tl"]
    [156 "net/tls_stream.tl"]
    [157 "crypto_p384.tl"]
    [158 "crypto_prime_curve.tl"]
    [159 "git_checkout_unicode17.tl"]
    [160 "git_checkout_unicode17_data.tl"]
    [161 "git_checkout_unicode_key.tl"]
    [_ ""]))