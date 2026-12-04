;# Restricted HMAC-SHA1 match for one OpenSSH hashed known_hosts candidate.
;#
;# OpenSSH v1 hashed selectors are `|1|base64(salt)|base64(hash)` where the
;# 20-byte salt is the HMAC-SHA1 key and the hash is the full 20-byte
;# HMAC-SHA1 of the canonical lookup token (`host` for port 22, otherwise
;# `[host]:port`). `matches` evaluates exactly one already-decoded candidate:
;# it borrows a typed `ssh_known_hosts_parse` identity and limits, renders the
;# token through that module's canonical `lookup-token`, borrows exact live
;# 20-byte salt and expected-digest owners, and returns only a match boolean.
;# There is no general HMAC, digest-returning, arbitrary-key or
;# algorithm-selection surface. SHA-1 is collision-broken; this module exists
;# only for known_hosts compatibility and must not be used for signatures,
;# KEX, packet MACs, TLS, passwords, package authenticity or new protocols.
;#
;# All public validation (limits, identity, the fixed token bound and both
;# owners' liveness and exact length) completes before any secret scratch is
;# created. The 64-byte key pad, inner digest and computed digest live in
;# cleanup-owned `crypto_secret` storage and are wiped on every exit; both
;# SHA-1 states finalize directly into those sinks through `crypto_sha1_git`'s
;# consuming raw seam and are wiped there. All 20 digest bytes are compared
;# with `crypto_secret`'s fixed-work difference loop. Control flow depends
;# only on public validity and token length.
;#
;# Hashed hostnames remain dictionary-guessable (OpenSSH documents the same
;# limitation). Volatile wipes and the closing stack scrub are regression
;# boundaries, not a side-channel certification or erasure of registers,
;# caches, dumps or swap.
;#
;# Usage: `(import stdlib.crypto_known_hosts_hmac_sha1)`
;#
;# ```typelisp
;# (import stdlib.byte_buf)
;# (import stdlib.base64)
;# (import stdlib.crypto_known_hosts_hmac_sha1 as hashed)
;# (import stdlib.crypto_secret as secret)
;# (import stdlib.ssh_known_hosts_parse as known)
;# (define (decode-20 [text : String]) : secret.SecretFixed
;#   (match (base64.decode (byte_buf.str-as-bytes (& text)) 20)
;#     [(base64.Base64DecodeOk raw)
;#       (match (secret.fixed-from-bytes (secret.Secret20) (byte_buf.as-bytes (& raw)))
;#         [(secret.SecretFixedOk owner) owner]
;#         [(secret.SecretFixedErr _) (secret.fixed-zero (secret.Secret20))])]
;#     [(base64.Base64DecodeErr _) (secret.fixed-zero (secret.Secret20))]))
;# (define (main) : i64
;#   (let
;#     [limits : known.KnownHostsLimits (known.default-limits)]
;#     [identity : known.KnownHostsIdentity
;#       (known.KnownHostsIdentity "example.com" (known.KnownHostsHostName) 22)]
;#     (with
;#       ([salt (decode-20 "AAECAwQFBgcICQoLDA0ODxAREhM=") secret.close-fixed]
;#        [expected (decode-20 "nnUK16ANsXd3hL31YfAkGOluSjU=") secret.close-fixed])
;#       (match (hashed.matches (& identity) (& limits) (& salt) (& expected))
;#         [(hashed.KnownHostsHashMatch true) 42]
;#         [_ 1]))))
;# ```
(import stdlib.byte_buf as buf)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_sha1_git as sha1)
(import stdlib.crypto_stack_scrub as scrub)
(import stdlib.ssh_known_hosts_parse as known)

;: Public failures; no payload contains salt, digest or pad bytes.
(defenum KnownHostsHashError
  (KnownHostsHashInvalidLimits)
  (KnownHostsHashInvalidIdentity)
  (KnownHostsHashTokenTooLong i64 i64)
  (KnownHostsHashSalt secret.SecretError)
  (KnownHostsHashExpected secret.SecretError)
  (KnownHostsHashSha1 sha1.GitSha1Error))

;: A complete 20-byte comparison result, or a public error with no match.
(defenum KnownHostsHashResult
  (:must-use)
  (KnownHostsHashMatch bool)
  (KnownHostsHashErr KnownHostsHashError))

;: Fixed hard bound on rendered token bytes: a 1024-byte host plus `[`, `]:`
;: and a five-digit port.
(define (max-token-bytes) : i64
  1032)

;: Test-only count of completed candidate evaluations, for the batch consumer.
(cfg
  test
  (define evaluations : i64
    0))

;: Test-only addresses of the last evaluation's pad, inner and computed
;: scratch, so wipe tests can inspect their closed headers. Never read here.
(cfg
  test
  (define scratch : (Array (MutPtr secret.SecretStorage) 3)
    (array
      (ptr-null : (MutPtr secret.SecretStorage))
      (ptr-null : (MutPtr secret.SecretStorage))
      (ptr-null : (MutPtr secret.SecretStorage)))))

;: Test-only: forget the recorded scratch addresses.
(cfg
  test
  (define (test-reset-scratch!) : unit
    (set! (array-ref scratch 0) (ptr-null : (MutPtr secret.SecretStorage)))
    (set! (array-ref scratch 1) (ptr-null : (MutPtr secret.SecretStorage)))
    (set! (array-ref scratch 2) (ptr-null : (MutPtr secret.SecretStorage)))))

;: A read pointer to exactly 20 bytes of a live exact-20 owner.
(define (exact-20 [owner : (& owner secret.SecretFixed)]) : secret.SecretReadResult
  (let
    [length : i64 (secret.fixed-length owner)]
    (cond
      [(= length 20)
        (unsafe
          (secret.fixed-read-pointer owner 0 20))]
      [(= length 0) (secret.SecretReadErr (secret.SecretClosed))]
      [else (secret.SecretReadErr (secret.SecretLengthMismatch 20 length))])))

;: Absorb one 64-byte pad and the message, then consume the state into an
;: exact 20-byte secret sink. The state is wiped on every path.
(unsafe
  (define (digest-pass!
    [pad : (Ptr u8)]
    [message : (Ptr u8)]
    [length : i64]
    [output : (MutPtr u8)]) : sha1.GitSha1FinalizeIntoResult
    (let
      [state : sha1.GitSha1State (sha1.new)]
      (match (unsafe
        (sha1.update-from-pointer! (&mut state) pad 64))
        [(GitSha1UpdateErr error)
          (sha1.wipe-state! (&mut state))
          (sha1.GitSha1FinalizeIntoErr error)]
        [(GitSha1UpdateOk)
          (match (unsafe
            (sha1.update-from-pointer! (&mut state) message length))
            [(GitSha1UpdateErr error)
              (sha1.wipe-state! (&mut state))
              (sha1.GitSha1FinalizeIntoErr error)]
            [(GitSha1UpdateOk)
              (unsafe
                (sha1.consume-finalize-into! (&mut state) output 20))])]))))

;: XOR all 64 pad bytes with one public constant.
(unsafe
  (define (xor-pad! [pad : (MutPtr u8)] [value : u8]) : unit
    (let
      [index : i64 0]
      (while (< index 64)
        (unsafe
          (ptr-write!
            (ptr-offset pad index)
            (bit-xor (ptr-read (ptr-offset pad index)) value)))
        (set! index (+ index 1))))))

;: RFC 2104 with a fixed 20-byte key: K0 is the key followed by 44 zero bytes.
;: Every caller has validated both 20-byte ranges and the public message.
(unsafe
  (define (evaluate-pointer
    [salt : (Ptr u8)]
    [expected : (Ptr u8)]
    [message : (Ptr u8)]
    [length : i64]) : KnownHostsHashResult
    (with
      ([pad (secret.fixed-zero (secret.Secret64)) secret.close-fixed]
        [inner (secret.fixed-zero (secret.Secret20)) secret.close-fixed]
        [computed (secret.fixed-zero (secret.Secret20)) secret.close-fixed])
      (let
        [pad-data : (MutPtr u8)
          (unsafe
            (secret.storage-data pad.handle.storage))]
        [inner-data : (MutPtr u8)
          (unsafe
            (secret.storage-data inner.handle.storage))]
        [computed-data : (MutPtr u8)
          (unsafe
            (secret.storage-data computed.handle.storage))]
        [index : i64 0]
        (cfg
          test
          (begin
            (set! (array-ref scratch 0) pad.handle.storage)
            (set! (array-ref scratch 1) inner.handle.storage)
            (set! (array-ref scratch 2) computed.handle.storage))
          unit)
        (while (< index 20)
          (unsafe
            (ptr-write!
              (ptr-offset pad-data index)
              (ptr-read (ptr-offset salt index))))
          (set! index (+ index 1)))
        (unsafe
          (xor-pad! pad-data (cast 0x36 : u8)))
        (match (unsafe
          (digest-pass!
            (ptr-cast pad-data : (Ptr u8))
            message
            length
            inner-data))
          [(GitSha1FinalizeIntoErr error)
            (KnownHostsHashErr (KnownHostsHashSha1 error))]
          [(GitSha1FinalizeIntoOk)
            (unsafe
              (xor-pad! pad-data (cast 0x6a : u8)))
            (match (unsafe
              (digest-pass!
                (ptr-cast pad-data : (Ptr u8))
                (ptr-cast inner-data : (Ptr u8))
                20
                computed-data))
              [(GitSha1FinalizeIntoErr error)
                (KnownHostsHashErr (KnownHostsHashSha1 error))]
              [(GitSha1FinalizeIntoOk)
                (if (=
                  (unsafe
                    (secret.difference-bits
                      (ptr-cast computed-data : (Ptr u8))
                      expected
                      20))
                  (cast 0 : u64))
                  (KnownHostsHashMatch true)
                  (KnownHostsHashMatch false))])])))))

;: Validate both exact-20 owners, then evaluate public message bytes.
(define (evaluate-bytes
  [salt : (& salt secret.SecretFixed)]
  [expected : (& expected secret.SecretFixed)]
  [message : (& message bytes)]) : KnownHostsHashResult
  (match (exact-20 salt)
    [(SecretReadErr error) (KnownHostsHashErr (KnownHostsHashSalt error))]
    [(SecretReadOk salt-data)
      (match (exact-20 expected)
        [(SecretReadErr error)
          (KnownHostsHashErr (KnownHostsHashExpected error))]
        [(SecretReadOk expected-data)
          (unsafe
            (evaluate-pointer
              salt-data
              expected-data
              (buf.bytes-data message)
              (buf.bytes-length message)))])]))

;: Public preflight: limits, canonical identity and the fixed token bound.
(define (matches-operation
  [identity : (& identity known.KnownHostsIdentity)]
  [limits : (& limits known.KnownHostsLimits)]
  [salt : (& salt secret.SecretFixed)]
  [expected : (& expected secret.SecretFixed)]) : KnownHostsHashResult
  (if (not (known.limits-valid? limits))
    (KnownHostsHashErr (KnownHostsHashInvalidLimits))
    (match (known.lookup-token identity limits)
      [(KnownHostsLookupErr _)
        (KnownHostsHashErr (KnownHostsHashInvalidIdentity))]
      [(KnownHostsLookupOk token)
        (let
          [view : (& token bytes) (buf.str-as-bytes (& token))]
          [length : i64 (buf.bytes-length view)]
          (if (> length (max-token-bytes))
            (KnownHostsHashErr
              (KnownHostsHashTokenTooLong length (max-token-bytes)))
            (evaluate-bytes salt expected view)))])))

;: Whether the full HMAC-SHA1 of `identity`'s canonical lookup token keyed by
;: the exact 20-byte `salt` equals the exact 20-byte `expected` digest.
(define (matches
  [identity : (& identity known.KnownHostsIdentity)]
  [limits : (& limits known.KnownHostsLimits)]
  [salt : (& salt secret.SecretFixed)]
  [expected : (& expected secret.SecretFixed)]) : KnownHostsHashResult
  (let
    [result : KnownHostsHashResult
      (matches-operation identity limits salt expected)]
    (cfg
      test
      (match result
        [(KnownHostsHashMatch _) (set! evaluations (+ evaluations 1))]
        [(KnownHostsHashErr _) unit])
      unit)
    (scrub.tree!)
    result))

;: Test-only RFC 2202 seam: the same fixed-key evaluation over arbitrary public
;: message bytes. Production builds contain no route to it.
(cfg
  test
  (define (test-message-matches
    [key : (& key secret.SecretFixed)]
    [message : (& message bytes)]
    [expected : (& expected secret.SecretFixed)]) : KnownHostsHashResult
    (let
      [result : KnownHostsHashResult (evaluate-bytes key expected message)]
      (scrub.tree!)
      result)))