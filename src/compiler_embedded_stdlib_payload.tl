;; Explicit compressed source inputs for the embedded stdlib payload.
(import stdlib.string)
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

(include-str-lzss
  payload-debug-unordered-hook
  "../stdlib/debug_unordered_hook.tl")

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

(include-str-lzss payload-crypto-p256-ecdsa "../stdlib/crypto_p256_ecdsa.tl")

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

(defenum CompilerEmbeddedStdlibPayload
  (CompilerEmbeddedStdlibPayloadNone)
  (CompilerEmbeddedStdlibPayloadSome (__tl_dyn-array u8)))

;; Embedded compressed buffers are immutable process-lifetime storage. Decoding
;; allocates the uncompressed source independently, so copying every compressed
;; byte here only adds transient work. Take an explicit shallow view of that
;; permanent storage instead.
(defmacro (compiler-embedded-stdlib-payload-copy [payload : Expr]) : CompilerEmbeddedStdlibPayload
  `(CompilerEmbeddedStdlibPayloadSome
    (unsafe
      (ptr-read (ptr-addr-of ,payload)))))

(define (compiler-embedded-stdlib-payload-dictionary) : (__tl_dyn-array u8)
  (unsafe
    (ptr-read (ptr-addr-of dictionary.payload-dictionary))))

(define (compiler-embedded-stdlib-payload-lookup [suffix : String]) : CompilerEmbeddedStdlibPayload
  (cond
    [(string.eq suffix "arena.tl")
      (compiler-embedded-stdlib-payload-copy payload-arena)]
    [(string.eq suffix "atomic.tl")
      (compiler-embedded-stdlib-payload-copy payload-atomic)]
    [(string.eq suffix "args.tl")
      (compiler-embedded-stdlib-payload-copy payload-args)]
    [(string.eq suffix "base64.tl")
      (compiler-embedded-stdlib-payload-copy payload-base64)]
    [(string.eq suffix "byte_buf.tl")
      (compiler-embedded-stdlib-payload-copy payload-byte-buf)]
    [(string.eq suffix "byte_buf_core.tl")
      (compiler-embedded-stdlib-payload-copy payload-byte-buf-core)]
    [(string.eq suffix "byte_le.tl")
      (compiler-embedded-stdlib-payload-copy payload-byte-le)]
    [(string.eq suffix "byte_reader.tl")
      (compiler-embedded-stdlib-payload-copy payload-byte-reader)]
    [(string.eq suffix "clone.tl")
      (compiler-embedded-stdlib-payload-copy payload-clone)]
    [(string.eq suffix "cpu.tl")
      (compiler-embedded-stdlib-payload-copy payload-cpu)]
    [(string.eq suffix "checked_size.tl")
      (compiler-embedded-stdlib-payload-copy payload-checked-size)]
    [(string.eq suffix "comptime.tl")
      (compiler-embedded-stdlib-payload-copy payload-comptime)]
    [(string.eq suffix "compress/adler32.tl")
      (compiler-embedded-stdlib-payload-copy payload-compress-adler32)]
    [(string.eq suffix "compress/deflate.tl")
      (compiler-embedded-stdlib-payload-copy payload-compress-deflate)]
    [(string.eq suffix "compress/zlib.tl")
      (compiler-embedded-stdlib-payload-copy payload-compress-zlib)]
    [(string.eq suffix "concurrency_registry.tl")
      (compiler-embedded-stdlib-payload-copy payload-concurrency-registry)]
    [(string.eq suffix "core_macros.tl")
      (compiler-embedded-stdlib-payload-copy payload-core-macros)]
    [(string.eq suffix "crypto_aes_core.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-aes-core)]
    [(string.eq suffix "crypto_hkdf_sha256.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-hkdf-sha256)]
    [(string.eq suffix "crypto_hmac_sha256.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-hmac-sha256)]
    [(string.eq suffix "crypto_secret.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-secret)]
    [(string.eq suffix "crypto_stack_scrub.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-stack-scrub)]
    [(string.eq suffix "crypto_sha1_git.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-sha1-git)]
    [(string.eq suffix "crypto_sha256.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-sha256)]
    [(string.eq suffix "crypto_sha512.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-sha512)]
    [(string.eq suffix "dense_list.tl")
      (compiler-embedded-stdlib-payload-copy payload-dense-list)]
    [(string.eq suffix "env.tl")
      (compiler-embedded-stdlib-payload-copy payload-env)]
    [(string.eq suffix "eq.tl")
      (compiler-embedded-stdlib-payload-copy payload-eq)]
    [(string.eq suffix "ffi.tl")
      (compiler-embedded-stdlib-payload-copy payload-ffi)]
    [(string.eq suffix "fs.tl")
      (compiler-embedded-stdlib-payload-copy payload-fs)]
    [(string.eq suffix "fs_rooted.tl")
      (compiler-embedded-stdlib-payload-copy payload-fs-rooted)]
    [(string.eq suffix "fs_rooted_linux.tl")
      (compiler-embedded-stdlib-payload-copy payload-fs-rooted-linux)]
    [(string.eq suffix "fs_rooted_windows.tl")
      (compiler-embedded-stdlib-payload-copy payload-fs-rooted-windows)]
    [(string.eq suffix "debug.tl")
      (compiler-embedded-stdlib-payload-copy payload-debug)]
    [(string.eq suffix "debug_unordered.tl")
      (compiler-embedded-stdlib-payload-copy payload-debug-unordered)]
    [(string.eq suffix "debug_unordered_hook.tl")
      (compiler-embedded-stdlib-payload-copy payload-debug-unordered-hook)]
    [(string.eq suffix "format.tl")
      (compiler-embedded-stdlib-payload-copy payload-format)]
    [(string.eq suffix "format_writer_core.tl")
      (compiler-embedded-stdlib-payload-copy payload-format-writer-core)]
    [(string.eq suffix "hash.tl")
      (compiler-embedded-stdlib-payload-copy payload-hash)]
    [(string.eq suffix "hashmap.tl")
      (compiler-embedded-stdlib-payload-copy payload-hashmap)]
    [(string.eq suffix "local_ipc.tl")
      (compiler-embedded-stdlib-payload-copy payload-local-ipc)]
    [(string.eq suffix "net.tl")
      (compiler-embedded-stdlib-payload-copy payload-net)]
    [(string.eq suffix "net/dns/wire.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-dns-wire)]
    [(string.eq suffix "net/http_head_codec.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-head-codec)]
    [(string.eq suffix "net/http_trailer.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-trailer)]
    [(string.eq suffix "net/http_trailer_policy.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-trailer-policy)]
    [(string.eq suffix "net/http_types.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-types)]
    [(string.eq suffix "net/ip.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-ip)]
    [(string.eq suffix "net/dns_name.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-dns-name)]
    [(string.eq suffix "net/resolver_config.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-config)]
    [(string.eq suffix "net/resolver_config_linux.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-config-linux)]
    [(string.eq suffix "net/tls_wire.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-tls-wire)]
    [(string.eq suffix "net/tls_transcript.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-tls-transcript)]
    [(string.eq suffix "io_core.tl")
      (compiler-embedded-stdlib-payload-copy payload-io-core)]
    [(string.eq suffix "io.tl")
      (compiler-embedded-stdlib-payload-copy payload-io)]
    [(string.eq suffix "iterator.tl")
      (compiler-embedded-stdlib-payload-copy payload-iterator)]
    [(string.eq suffix "json.tl")
      (compiler-embedded-stdlib-payload-copy payload-json)]
    [(string.eq suffix "math.tl")
      (compiler-embedded-stdlib-payload-copy payload-math)]
    [(string.eq suffix "msvc.tl")
      (compiler-embedded-stdlib-payload-copy payload-msvc)]
    [(string.eq suffix "process.tl")
      (compiler-embedded-stdlib-payload-copy payload-process)]
    [(string.eq suffix "process_borrowed.tl")
      (compiler-embedded-stdlib-payload-copy payload-process-borrowed)]
    [(string.eq suffix "process_runtime.tl")
      (compiler-embedded-stdlib-payload-copy payload-process-runtime)]
    [(string.eq suffix "profile.tl")
      (compiler-embedded-stdlib-payload-copy payload-profile)]
    [(string.eq suffix "queue.tl")
      (compiler-embedded-stdlib-payload-copy payload-queue)]
    [(string.eq suffix "random.tl")
      (compiler-embedded-stdlib-payload-copy payload-random)]
    [(string.eq suffix "result.tl")
      (compiler-embedded-stdlib-payload-copy payload-result)]
    [(string.eq suffix "runtime.tl")
      (compiler-embedded-stdlib-payload-copy payload-runtime)]
    [(string.eq suffix "serialize.tl")
      (compiler-embedded-stdlib-payload-copy payload-serialize)]
    [(string.eq suffix "sort.tl")
      (compiler-embedded-stdlib-payload-copy payload-sort)]
    [(string.eq suffix "sync.tl")
      (compiler-embedded-stdlib-payload-copy payload-sync)]
    [(string.eq suffix "string.tl")
      (compiler-embedded-stdlib-payload-copy payload-string)]
    [(string.eq suffix "string_utf8.tl")
      (compiler-embedded-stdlib-payload-copy payload-string-utf8)]
    [(string.eq suffix "str_cat.tl")
      (compiler-embedded-stdlib-payload-copy payload-str-cat)]
    [(string.eq suffix "str_cat_runtime.tl")
      (compiler-embedded-stdlib-payload-copy payload-str-cat-runtime)]
    [(string.eq suffix "test.tl")
      (compiler-embedded-stdlib-payload-copy payload-test)]
    [(string.eq suffix "thread.tl")
      (compiler-embedded-stdlib-payload-copy payload-thread)]
    [(string.eq suffix "time.tl")
      (compiler-embedded-stdlib-payload-copy payload-time)]
    [(string.eq suffix "text_buf.tl")
      (compiler-embedded-stdlib-payload-copy payload-text-buf)]
    [(string.eq suffix "text_buf_borrowed.tl")
      (compiler-embedded-stdlib-payload-copy payload-text-buf-borrowed)]
    [(string.eq suffix "text_buf_family.tl")
      (compiler-embedded-stdlib-payload-copy payload-text-buf-family)]
    [(string.eq suffix "vector.tl")
      (compiler-embedded-stdlib-payload-copy payload-vector)]
    [(string.eq suffix "io_caller_result.tl")
      (compiler-embedded-stdlib-payload-copy payload-io-caller-result)]
    [(string.eq suffix "option.tl")
      (compiler-embedded-stdlib-payload-copy payload-option)]
    [(string.eq suffix "set.tl")
      (compiler-embedded-stdlib-payload-copy payload-set)]
    [(string.eq suffix "string_caller_result.tl")
      (compiler-embedded-stdlib-payload-copy payload-string-caller-result)]
    [(string.eq suffix "asn1_der.tl")
      (compiler-embedded-stdlib-payload-copy payload-asn1-der)]
    [(string.eq suffix "pem.tl")
      (compiler-embedded-stdlib-payload-copy payload-pem)]
    [(string.eq suffix "x509_time.tl")
      (compiler-embedded-stdlib-payload-copy payload-x509-time)]
    [(string.eq suffix "x509.tl")
      (compiler-embedded-stdlib-payload-copy payload-x509)]
    [(string.eq suffix "leb128.tl")
      (compiler-embedded-stdlib-payload-copy payload-leb128)]
    [(string.eq suffix "process_harness.tl")
      (compiler-embedded-stdlib-payload-copy payload-process-harness)]
    [(string.eq suffix "process_harness_record.tl")
      (compiler-embedded-stdlib-payload-copy payload-process-harness-record)]
    [(string.eq suffix "crypto_random.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-random)]
    [(string.eq suffix "local_ipc_slots.tl")
      (compiler-embedded-stdlib-payload-copy payload-local-ipc-slots)]
    [(string.eq suffix "net/connect.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-connect)]
    [(string.eq suffix "net/http_auth.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-auth)]
    [(string.eq suffix "net/http_auth_wire.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-auth-wire)]
    [(string.eq suffix "net/http_body_decode.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-body-decode)]
    [(string.eq suffix "net/http_body_encode.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-body-encode)]
    [(string.eq suffix "net/http_body_source.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-body-source)]
    [(string.eq suffix "net/http_collect.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-collect)]
    [(string.eq suffix "net/http_connector.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-connector)]
    [(string.eq suffix "net/http_exchange.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-exchange)]
    [(string.eq suffix "net/http_origin_auth.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-origin-auth)]
    [(string.eq suffix "net/http_pool.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-pool)]
    [(string.eq suffix "net/http_redirect_chain.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-redirect-chain)]
    [(string.eq suffix "net/http_redirect.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-redirect)]
    [(string.eq suffix "net_linux_core.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-linux-core)]
    [(string.eq suffix "net_linux_sys.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-linux-sys)]
    [(string.eq suffix "net_linux.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-linux)]
    [(string.eq suffix "net/resolver_cache.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-cache)]
    [(string.eq suffix "net/resolver_config/adapters_windows.tl")
      (compiler-embedded-stdlib-payload-copy
        payload-net-resolver-config-adapters-windows)]
    [(string.eq suffix "net/resolver_config_windows.tl")
      (compiler-embedded-stdlib-payload-copy
        payload-net-resolver-config-windows)]
    [(string.eq suffix "net/resolver_hosts_windows.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-hosts-windows)]
    [(string.eq suffix "net/resolver_iphelper_windows.tl")
      (compiler-embedded-stdlib-payload-copy
        payload-net-resolver-iphelper-windows)]
    [(string.eq suffix "net/resolver_linux.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-linux)]
    [(string.eq suffix "net/resolver_policy.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-policy)]
    [(string.eq suffix "net/resolver_query.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-query)]
    [(string.eq suffix "net/resolver_socket.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-socket)]
    [(string.eq suffix "net/resolver.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver)]
    [(string.eq suffix "net/resolver_windows.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-resolver-windows)]
    [(string.eq suffix "net/url.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-url)]
    [(string.eq suffix "net_windows_socket.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-windows-socket)]
    [(string.eq suffix "net_windows_tcp.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-windows-tcp)]
    [(string.eq suffix "net_windows.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-windows)]
    [(string.eq suffix "net_windows_udp.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-windows-udp)]
    [(string.eq suffix "net_windows_winsock.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-windows-winsock)]
    [(string.eq suffix "crypto_aes256_ctr.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-aes256-ctr)]
    [(string.eq suffix "crypto_bcrypt_pbkdf.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-bcrypt-pbkdf)]
    [(string.eq suffix "crypto_known_hosts_hmac_sha1.tl")
      (compiler-embedded-stdlib-payload-copy
        payload-crypto-known-hosts-hmac-sha1)]
    [(string.eq suffix "crypto_operation_poll.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-operation-poll)]
    [(string.eq suffix "ssh_known_hosts_parse.tl")
      (compiler-embedded-stdlib-payload-copy payload-ssh-known-hosts-parse)]
    [(string.eq suffix "crypto_ghash_core.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-ghash-core)]
    [(string.eq suffix "crypto_aes128_gcm.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-aes128-gcm)]
    [(string.eq suffix "crypto_p256.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-p256)]
    [(string.eq suffix "crypto_p256_secret.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-p256-secret)]
    [(string.eq suffix "crypto_p256_ecdh.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-p256-ecdh)]
    [(string.eq suffix "crypto_p256_ecdsa.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-p256-ecdsa)]
    [(string.eq suffix "crypto_rsa_core.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-rsa-core)]
    [(string.eq suffix "crypto_rsa_verify.tl")
      (compiler-embedded-stdlib-payload-copy payload-crypto-rsa-verify)]
    [(string.eq suffix "x509_trust.tl")
      (compiler-embedded-stdlib-payload-copy payload-x509-trust)]
    [(string.eq suffix "x509_path.tl")
      (compiler-embedded-stdlib-payload-copy payload-x509-path)]
    [(string.eq suffix "tls_schedule.tl")
      (compiler-embedded-stdlib-payload-copy payload-tls-schedule)]
    [(string.eq suffix "tls_record.tl")
      (compiler-embedded-stdlib-payload-copy payload-tls-record)]
    [(string.eq suffix "net/tls_client_hello.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-tls-client-hello)]
    [(string.eq suffix "net/tls_client_keys.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-tls-client-keys)]
    [(string.eq suffix "net/tls_client_verify.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-tls-client-verify)]
    [(string.eq suffix "net/tls_client.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-tls-client)]
    [(string.eq suffix "net/http_client.tl")
      (compiler-embedded-stdlib-payload-copy payload-net-http-client)]
    [else (CompilerEmbeddedStdlibPayloadNone)]))

(define (compiler-embedded-stdlib-payload-suffix-count) : i64
  149)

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
    [91 "debug_unordered_hook.tl"]
    [92 "crypto_random.tl"]
    [93 "local_ipc_slots.tl"]
    [94 "net/connect.tl"]
    [95 "net/http_auth.tl"]
    [96 "net/http_auth_wire.tl"]
    [97 "net/http_body_decode.tl"]
    [98 "net/http_body_encode.tl"]
    [99 "net/http_body_source.tl"]
    [100 "net/http_collect.tl"]
    [101 "net/http_connector.tl"]
    [102 "net/http_exchange.tl"]
    [103 "net/http_origin_auth.tl"]
    [104 "net/http_pool.tl"]
    [105 "net/http_redirect_chain.tl"]
    [106 "net/http_redirect.tl"]
    [107 "net_linux_core.tl"]
    [108 "net_linux_sys.tl"]
    [109 "net_linux.tl"]
    [110 "net/resolver_cache.tl"]
    [111 "net/resolver_config/adapters_windows.tl"]
    [112 "net/resolver_config_windows.tl"]
    [113 "net/resolver_hosts_windows.tl"]
    [114 "net/resolver_iphelper_windows.tl"]
    [115 "net/resolver_linux.tl"]
    [116 "net/resolver_policy.tl"]
    [117 "net/resolver_query.tl"]
    [118 "net/resolver_socket.tl"]
    [119 "net/resolver.tl"]
    [120 "net/resolver_windows.tl"]
    [121 "net/url.tl"]
    [122 "net_windows_socket.tl"]
    [123 "net_windows_tcp.tl"]
    [124 "net_windows.tl"]
    [125 "net_windows_udp.tl"]
    [126 "net_windows_winsock.tl"]
    [127 "crypto_aes256_ctr.tl"]
    [128 "crypto_bcrypt_pbkdf.tl"]
    [129 "crypto_known_hosts_hmac_sha1.tl"]
    [130 "crypto_operation_poll.tl"]
    [131 "ssh_known_hosts_parse.tl"]
    [132 "crypto_ghash_core.tl"]
    [133 "crypto_aes128_gcm.tl"]
    [134 "crypto_p256.tl"]
    [135 "crypto_p256_secret.tl"]
    [136 "crypto_p256_ecdh.tl"]
    [137 "crypto_p256_ecdsa.tl"]
    [138 "crypto_rsa_core.tl"]
    [139 "crypto_rsa_verify.tl"]
    [140 "x509_trust.tl"]
    [141 "x509_path.tl"]
    [142 "tls_schedule.tl"]
    [143 "tls_record.tl"]
    [144 "net/tls_client_hello.tl"]
    [145 "net/tls_client_keys.tl"]
    [146 "net/tls_client_verify.tl"]
    [147 "net/tls_client.tl"]
    [148 "net/http_client.tl"]
    [_ ""]))