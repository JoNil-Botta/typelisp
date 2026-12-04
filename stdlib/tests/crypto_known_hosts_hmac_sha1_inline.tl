(cfg test (import stdlib.base64))
(cfg test (import stdlib.byte_buf))
(cfg test (import stdlib.crypto_known_hosts_hmac_sha1 as hashed))
(cfg test (import stdlib.crypto_secret as secret))
(cfg test (import stdlib.crypto_sha1_git as sha1))
(cfg test (import stdlib.iterator))
(cfg test (import stdlib.profile))
(cfg test (import stdlib.ssh_known_hosts_parse as known))
(cfg test (import stdlib.string))
(cfg test (import stdlib.test))
(cfg test (import stdlib.tests.crypto_aes_core_inline as vectors))

;; `ssh-keygen -H` output (OpenSSH 10.6p1) for the hosts in `generated-identity`
;; order, and the issue-pinned selectors with salt bytes 00..13.
(cfg
  test
  (include-str generated-lines "stdlib/tests/fixtures/openssh-known-hosts/ssh-keygen-hashed.txt"))
(cfg
  test
  (include-str pinned-lines "stdlib/tests/fixtures/openssh-known-hosts/pinned-salt.txt"))

;: Decode one public 20-byte base64 field into an exact secret owner.
(cfg
  test
  (define (decode-20 [text : (& text str)]) : secret.SecretFixed
    (match (base64.decode (byte_buf.str-as-bytes text) 20)
      [(Base64DecodeOk raw)
        (match (secret.fixed-from-bytes
          (secret.Secret20)
          (byte_buf.as-bytes (& raw)))
          [(SecretFixedOk owner) owner]
          [(SecretFixedErr _)
            (test.assert-true false "selector field is 20 bytes")
            (secret.fixed-zero (secret.Secret20))])]
      [(Base64DecodeErr _)
        (test.assert-true false "selector field is canonical base64")
        (secret.fixed-zero (secret.Secret20))])))

;: The `index`th non-empty line of a checked-in fixture.
(cfg
  test
  (define (fixture-line [text : (& text str)] [index : i64]) : String
    (let
      [start : i64 0]
      [line : i64 0]
      (while (< line index)
        (set! start (+ (string.index-of-byte text start (cast 10 : u8)) 1))
        (set! line (+ line 1)))
      (let
        [end : i64 (string.index-of-byte text start (cast 10 : u8))]
        (string.slice text start (- end start))))))

;: Salt (field 1) or digest (field 2) of a `|1|salt|hash keytype key` line.
(cfg
  test
  (define (selector-field [line : (& line str)] [field : i64]) : String
    (let
      [salt-end : i64 (string.index-of-byte line 3 (cast 124 : u8))]
      [hash-end : i64 (string.index-of-byte line salt-end (cast 32 : u8))]
      (test.assert-true
        (string.eq (string.slice line 0 3) "|1|")
        "v1 selector magic")
      (if (= field 1)
        (string.slice line 3 (- salt-end 3))
        (string.slice line (+ salt-end 1) (- hash-end (+ salt-end 1)))))))

;: A typed identity from public host/kind/port parts.
(cfg
  test
  (define (identity [host : String] [ipv6 : bool] [port : i64]) : known.KnownHostsIdentity
    (known.KnownHostsIdentity
      host
      (if ipv6
        (known.KnownHostsHostIpv6)
        (known.KnownHostsHostName))
      port)))

;: Evaluate one identity against borrowed owners; errors read as `false`.
(cfg
  test
  (define (match?
    [who : (& who known.KnownHostsIdentity)]
    [salt : (& salt secret.SecretFixed)]
    [expected : (& expected secret.SecretFixed)]) : bool
    (let
      [limits : known.KnownHostsLimits (known.default-limits)]
      (match (hashed.matches who (& limits) salt expected)
        [(KnownHostsHashMatch value) value]
        [(KnownHostsHashErr _)
          (test.assert-true false "known_hosts evaluation should not fail")
          false]))))

;: Evaluate fixture line `index` against `who`.
(cfg
  test
  (define (line-match?
    [text : (& text str)]
    [index : i64]
    [who : known.KnownHostsIdentity]) : bool
    (let
      [line : String (fixture-line text index)]
      (with
        ([salt (decode-20 (& (selector-field (& line) 1))) secret.close-fixed]
          [expected
            (decode-20 (& (selector-field (& line) 2)))
            secret.close-fixed])
        (match? (& who) (& salt) (& expected))))))

;: Identity `index` of the generated fixture.
(cfg
  test
  (define (generated-identity [index : i64]) : known.KnownHostsIdentity
    (match index
      [0 (identity "example.com" false 22)]
      [1 (identity "example.com" false 2222)]
      [2 (identity "2001:db8::1" true 22)]
      [3 (identity "2001:db8::1" true 2222)]
      [4 (identity "a.example" false 22)]
      [5
        (identity
          "host-55-bytes-padding-boundary-xxxxxxxxxxxxx.example.net"
          false
          22)]
      [_ (identity "git.example.org" false 65535)])))

;: RFC 2202 fixed-key case through the test-only message seam.
(cfg
  test
  (define (rfc-case
    [key-hex : String]
    [message : byte_buf.ByteBuf]
    [digest-hex : String]) : unit
    (with
      ([key (vectors.fixed-hex (secret.Secret20) key-hex) secret.close-fixed]
        [expected
          (vectors.fixed-hex (secret.Secret20) digest-hex)
          secret.close-fixed])
      (match (hashed.test-message-matches
        (& key)
        (byte_buf.as-bytes (& message))
        (& expected))
        [(KnownHostsHashMatch true) unit]
        [_ (test.assert-true false "RFC 2202 digest")]))))

;: `count` copies of `value`.
(cfg
  test
  (define (repeated [count : i64] [value : u8]) : byte_buf.ByteBuf
    (let
      [result : byte_buf.ByteBuf (byte_buf.new)]
      (for [_ (iterator.range 0 count)]
        (set! result (byte_buf.push result value)))
      result)))

;: Independent public-container HMAC route: SHA1((K0^opad) || SHA1((K0^ipad) || m)).
(cfg
  test
  (define (reference-digest
    [salt : (& salt (Array u8 20))]
    [message : (& message bytes)]) : (Array u8 20)
    (let
      [inner-input : byte_buf.ByteBuf (byte_buf.new)]
      [outer-input : byte_buf.ByteBuf (byte_buf.new)]
      (for [i (iterator.range 0 64)]
        (let
          [key : u8
            (if (< i 20)
              (array-ref (deref salt) i)
              (cast 0 : u8))]
          (set!
            inner-input
            (byte_buf.push inner-input (bit-xor key (cast 0x36 : u8))))
          (set!
            outer-input
            (byte_buf.push outer-input (bit-xor key (cast 0x5c : u8))))))
      (for [i (iterator.range 0 (byte_buf.bytes-length message))]
        (set!
          inner-input
          (byte_buf.push inner-input (byte_buf.bytes-ref message i))))
      (match (sha1.git-digest (byte_buf.as-bytes (& inner-input)))
        [(GitSha1FinalizeOk inner)
          (for [i (iterator.range 0 20)]
            (set!
              outer-input
              (byte_buf.push outer-input (sha1.digest-byte (& inner) i))))]
        [(GitSha1FinalizeErr _)
          (test.assert-true false "reference inner digest")])
      (match (sha1.git-digest (byte_buf.as-bytes (& outer-input)))
        [(GitSha1FinalizeOk outer) (sha1.digest-bytes (& outer))]
        [(GitSha1FinalizeErr _)
          (test.assert-true false "reference outer digest")
          (make-array u8 20)]))))

;: Exact secret owner from public array bytes.
(cfg
  test
  (define (owner-from [value : (& value (Array u8 20))]) : secret.SecretFixed
    (let
      [raw : byte_buf.ByteBuf (byte_buf.new)]
      (for [i (iterator.range 0 20)]
        (set! raw (byte_buf.push raw (array-ref (deref value) i))))
      (match (secret.fixed-from-bytes
        (secret.Secret20)
        (byte_buf.as-bytes (& raw)))
        [(SecretFixedOk owner) owner]
        [(SecretFixedErr _) (secret.fixed-zero (secret.Secret20))]))))

;: Compare the leaf with the reference route for one identity, plus a mismatch
;: in digest byte `flip`.
(cfg
  test
  (define (agrees
    [who : known.KnownHostsIdentity]
    [token-length : i64]
    [flip : i64]) : unit
    (let
      [limits : known.KnownHostsLimits (known.default-limits)]
      [salt-bytes : (Array u8 20) (make-array u8 20)]
      (for [i (iterator.range 0 20)]
        (set! (array-ref salt-bytes i) (cast (+ (* i 7) 3) : u8)))
      (match (known.lookup-token (& who) (& limits))
        [(KnownHostsLookupOk token)
          (test.assert-i64-eq
            (string-length (& token))
            token-length
            "token boundary length")
          (let
            [digest : (Array u8 20)
              (reference-digest
                (& salt-bytes)
                (byte_buf.str-as-bytes (& token)))]
            (with
              ([salt (owner-from (& salt-bytes)) secret.close-fixed]
                [expected (owner-from (& digest)) secret.close-fixed])
              (test.assert-true
                (match? (& who) (& salt) (& expected))
                "leaf agrees with reference"))
            (set!
              (array-ref digest flip)
              (bit-xor (array-ref digest flip) (cast 1 : u8)))
            (with
              ([salt (owner-from (& salt-bytes)) secret.close-fixed]
                [expected (owner-from (& digest)) secret.close-fixed])
              (test.assert-false
                (match? (& who) (& salt) (& expected))
                "one flipped digest bit")))]
        [(KnownHostsLookupErr _)
          (test.assert-true false "boundary identity is canonical")]))))

;: A host of `count` bytes made of `a` with a dot near the middle.
(cfg
  test
  (define (host-of [count : i64]) : String
    (let
      [raw : byte_buf.ByteBuf (repeated count (cast 97 : u8))]
      (byte_buf.to-string raw))))

;: Header word `index` of fixture storage (0 state, 2 length).
(cfg
  test
  (define (header-word [storage : (MutPtr secret.SecretStorage)] [index : i64]) : u64
    (unsafe
      (ptr-read (ptr-offset (ptr-cast storage : (Ptr u64)) index)))))

;: True when storage is closed and its whole `capacity` is zero.
(cfg
  test
  (define (wiped? [storage : (MutPtr secret.SecretStorage)] [capacity : i64]) : bool
    (let
      [zero : bool (not (ptr-null? storage))]
      (when
        zero
        (for [i (iterator.range 0 capacity)]
          (when
            (!=
              (unsafe
                (ptr-read
                  (ptr-offset
                    (ptr-cast (secret.storage-data storage) : (Ptr u8))
                    i)))
              (cast 0 : u8))
            (set! zero false))))
      (and
        zero
        (= (header-word storage 0) (secret.state-closed))
        (= (header-word storage 2) (cast 0 : u64))))))

;: Forget the last evaluation's scratch addresses.
(cfg
  test
  (define (reset-scratch!) : unit
    (hashed.test-reset-scratch!)))

;: Whether no evaluation created scratch since the last reset.
(cfg
  test
  (define (no-scratch?) : bool
    (all? [i (iterator.range 0 3)]
      (ptr-null? (array-ref hashed.scratch i)))))

;: First and last digest/salt byte positions.
(cfg
  test
  (define edge-positions : (Array i64 2)
    (array 0 19)))

;: Bare token lengths around SHA-1 padding and block transitions.
(cfg
  test
  (define padding-lengths : (Array i64 5)
    (array 55 56 63 64 65)))

;: Expect one public error and no scratch creation.
(cfg
  test
  (define (expect-error
    [result : hashed.KnownHostsHashResult]
    [message : String]) : hashed.KnownHostsHashError
    (match result
      [(KnownHostsHashErr error) error]
      [(KnownHostsHashMatch _)
        (test.assert-true false message)
        (hashed.KnownHostsHashInvalidLimits)])))

(cfg
  test
  (test
    known-hosts-hmac-rfc2202-fixed-key-cases
    (begin
      (rfc-case
        "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"
        (byte_buf.append-string (byte_buf.new) "Hi There")
        "b617318655057264e28bc0b6fb378c8ef146be00")
      (rfc-case
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        (repeated 50 (cast 0xdd : u8))
        "125d7342b9ac11cd91a39af48aa17b4f63f175d3")
      (rfc-case
        "0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c"
        (byte_buf.append-string (byte_buf.new) "Test With Truncation")
        "4c1a03424b55e07fe7f27be1d58bb9324a9a5a04"))))

(cfg
  test
  (test
    known-hosts-hmac-pinned-selectors
    (begin
      (test.assert-true
        (line-match? (& pinned-lines) 0 (identity "example.com" false 22))
        "example.com")
      (test.assert-true
        (line-match? (& pinned-lines) 1 (identity "example.com" false 2222))
        "[example.com]:2222")
      (test.assert-true
        (line-match? (& pinned-lines) 2 (identity "2001:db8::1" true 22))
        "2001:db8::1")
      (test.assert-true
        (line-match? (& pinned-lines) 3 (identity "2001:db8::1" true 2222))
        "[2001:db8::1]:2222")
      (test.assert-false
        (line-match? (& pinned-lines) 0 (identity "example.com" false 2222))
        "default selector rejects nondefault port")
      (test.assert-false
        (line-match? (& pinned-lines) 1 (identity "example.com" false 22))
        "port selector rejects default port")
      (test.assert-false
        (line-match? (& pinned-lines) 0 (identity "example.org" false 22))
        "wrong host"))))

(cfg
  test
  (test
    known-hosts-hmac-ssh-keygen-fixture
    (for [index (iterator.range 0 7)]
      (test.assert-true
        (line-match? (& generated-lines) index (generated-identity index))
        "ssh-keygen -H selector")
      (test.assert-false
        (line-match?
          (& generated-lines)
          index
          (generated-identity (% (+ index 1) 7)))
        "selector rejects the next host"))))

(cfg
  test
  (test
    known-hosts-hmac-wrong-salt-and-digest-bytes
    (let
      [line : String (fixture-line (& pinned-lines) 0)]
      [who : known.KnownHostsIdentity (identity "example.com" false 22)]
      [salt-text : String (selector-field (& line) 1)]
      [hash-text : String (selector-field (& line) 2)]
      [salt-raw : byte_buf.ByteBuf (byte_buf.new)]
      [hash-raw : byte_buf.ByteBuf (byte_buf.new)]
      (match (base64.decode (byte_buf.str-as-bytes (& salt-text)) 20)
        [(Base64DecodeOk raw) (set! salt-raw raw)]
        [(Base64DecodeErr _) (test.assert-true false "salt")])
      (match (base64.decode (byte_buf.str-as-bytes (& hash-text)) 20)
        [(Base64DecodeOk raw) (set! hash-raw raw)]
        [(Base64DecodeErr _) (test.assert-true false "hash")])
      (let
        [salt-bytes : (Array u8 20) (make-array u8 20)]
        [hash-bytes : (Array u8 20) (make-array u8 20)]
        (for [i (iterator.range 0 20)]
          (set!
            (array-ref salt-bytes i)
            (byte_buf.bytes-ref (byte_buf.as-bytes (& salt-raw)) i))
          (set!
            (array-ref hash-bytes i)
            (byte_buf.bytes-ref (byte_buf.as-bytes (& hash-raw)) i)))
        (with
          ([salt (owner-from (& salt-bytes)) secret.close-fixed]
            [expected (owner-from (& hash-bytes)) secret.close-fixed])
          (test.assert-true
            (match? (& who) (& salt) (& expected))
            "baseline match"))
        (for [edge (iterator.range 0 2)]
          (let
            [position : i64 (array-ref edge-positions edge)]
            [wrong-salt : (Array u8 20) salt-bytes]
            [wrong-hash : (Array u8 20) hash-bytes]
            (set!
              (array-ref wrong-salt position)
              (bit-xor (array-ref wrong-salt position) (cast 0x80 : u8)))
            (set!
              (array-ref wrong-hash position)
              (bit-xor (array-ref wrong-hash position) (cast 0x01 : u8)))
            (with
              ([salt (owner-from (& wrong-salt)) secret.close-fixed]
                [expected (owner-from (& hash-bytes)) secret.close-fixed])
              (test.assert-false
                (match? (& who) (& salt) (& expected))
                "wrong salt byte"))
            (with
              ([salt (owner-from (& salt-bytes)) secret.close-fixed]
                [expected (owner-from (& wrong-hash)) secret.close-fixed])
              (test.assert-false
                (match? (& who) (& salt) (& expected))
                "first/last digest byte mismatch"))))))))

(cfg
  test
  (test
    known-hosts-hmac-padding-and-maximum-token-boundaries
    (begin
      ;; Bare tokens of 55, 56, 63, 64 and 65 bytes cross SHA-1 padding/blocks.
      (for [index (iterator.range 0 5)]
        (let
          [length : i64 (array-ref padding-lengths index)]
          (agrees (identity (host-of length) false 22) length 0)
          (agrees (identity (host-of length) false 22) length 19)))
      ;; `[host]:2222` adds seven bytes; maximum default token is 1032 bytes.
      (agrees (identity (host-of 57) false 2222) 64 10)
      (agrees (identity (host-of 1024) false 65535) 1032 19)
      (agrees (identity "2001:db8::1" true 22) 11 0))))

(cfg
  test
  (test
    known-hosts-hmac-public-preflight-before-scratch
    (let
      [limits : known.KnownHostsLimits (known.default-limits)]
      [wide : known.KnownHostsLimits (known.default-limits)]
      [bad-limits : known.KnownHostsLimits (known.default-limits)]
      [who : known.KnownHostsIdentity (identity "example.com" false 22)]
      [upper : known.KnownHostsIdentity (identity "Example.com" false 22)]
      [no-port : known.KnownHostsIdentity (identity "example.com" false 0)]
      [long : known.KnownHostsIdentity (identity (host-of 1030) false 2222)]
      [salt : secret.SecretFixed (secret.fixed-zero (secret.Secret20))]
      [expected : secret.SecretFixed (secret.fixed-zero (secret.Secret20))]
      [short : secret.SecretFixed (secret.fixed-zero (secret.Secret16))]
      [wide-owner : secret.SecretFixed (secret.fixed-zero (secret.Secret32))]
      [before : i64 hashed.evaluations]
      (set! wide.max-host-bytes 2048)
      (set! bad-limits.max-host-bytes 0)
      (reset-scratch!)
      (match (expect-error
        (hashed.matches (& who) (& bad-limits) (& salt) (& expected))
        "invalid limits")
        [(KnownHostsHashInvalidLimits) unit]
        [_ (test.assert-true false "invalid limits error")])
      (match (expect-error
        (hashed.matches (& upper) (& limits) (& salt) (& expected))
        "uppercase")
        [(KnownHostsHashInvalidIdentity) unit]
        [_ (test.assert-true false "noncanonical host error")])
      (match (expect-error
        (hashed.matches (& no-port) (& limits) (& salt) (& expected))
        "port 0")
        [(KnownHostsHashInvalidIdentity) unit]
        [_ (test.assert-true false "invalid port error")])
      (match (expect-error
        (hashed.matches (& long) (& wide) (& salt) (& expected))
        "token bound")
        [(KnownHostsHashTokenTooLong 1037 1032) unit]
        [_ (test.assert-true false "token bound error")])
      (match (expect-error
        (hashed.matches (& who) (& limits) (& short) (& expected))
        "short salt")
        [(KnownHostsHashSalt (SecretLengthMismatch 20 16)) unit]
        [_ (test.assert-true false "short salt error")])
      (match (expect-error
        (hashed.matches (& who) (& limits) (& wide-owner) (& expected))
        "salt32")
        [(KnownHostsHashSalt (SecretLengthMismatch 20 32)) unit]
        [_ (test.assert-true false "wide salt error")])
      (match (expect-error
        (hashed.matches (& who) (& limits) (& salt) (& short))
        "short digest")
        [(KnownHostsHashExpected (SecretLengthMismatch 20 16)) unit]
        [_ (test.assert-true false "short digest error")])
      (let
        [closed-salt : secret.SecretFixed
          (unsafe
            (secret.SecretFixed
              (secret.SecretHandle
                salt.handle.storage
                (+ salt.handle.generation 1))))]
        [closed-expected : secret.SecretFixed
          (unsafe
            (secret.SecretFixed
              (secret.SecretHandle
                expected.handle.storage
                (+ expected.handle.generation 1))))]
        (match (expect-error
          (hashed.matches (& who) (& limits) (& closed-salt) (& expected))
          "stale salt")
          [(KnownHostsHashSalt (SecretClosed)) unit]
          [_ (test.assert-true false "stale salt error")])
        (match (expect-error
          (hashed.matches (& who) (& limits) (& salt) (& closed-expected))
          "stale digest")
          [(KnownHostsHashExpected (SecretClosed)) unit]
          [_ (test.assert-true false "stale digest error")])
        (secret.close-fixed closed-salt)
        (secret.close-fixed closed-expected))
      (test.assert-true
        (no-scratch?)
        "rejected input creates no secret scratch")
      (test.assert-i64-eq
        hashed.evaluations
        before
        "errors publish no evaluation")
      (test.assert-i64-eq
        (secret.fixed-length (& salt))
        20
        "borrowed salt stays live")
      (secret.close-fixed salt)
      (secret.close-fixed expected)
      (secret.close-fixed short)
      (secret.close-fixed wide-owner))))

(cfg
  test
  (test
    known-hosts-hmac-scratch-wiped-and-one-evaluation-per-call
    (let
      [before : i64 hashed.evaluations]
      (reset-scratch!)
      (test.assert-true
        (line-match? (& pinned-lines) 0 (identity "example.com" false 22))
        "match")
      (test.assert-true
        (wiped? (array-ref hashed.scratch 0) 64)
        "pad wiped after match")
      (test.assert-true
        (wiped? (array-ref hashed.scratch 1) 20)
        "inner digest wiped")
      (test.assert-true
        (wiped? (array-ref hashed.scratch 2) 20)
        "computed digest wiped")
      (reset-scratch!)
      (test.assert-false
        (line-match? (& pinned-lines) 0 (identity "example.org" false 22))
        "mismatch")
      (test.assert-true
        (wiped? (array-ref hashed.scratch 0) 64)
        "pad wiped after mismatch")
      (test.assert-true
        (wiped? (array-ref hashed.scratch 1) 20)
        "inner wiped after mismatch")
      (test.assert-true
        (wiped? (array-ref hashed.scratch 2) 20)
        "computed wiped after mismatch")
      (unsafe
        (secret.storage-close
          (secret.SecretHandle
            (array-ref hashed.scratch 0)
            (cast (header-word (array-ref hashed.scratch 0) 1) : i64))))
      (test.assert-true
        (wiped? (array-ref hashed.scratch 0) 64)
        "second close is inert")
      (test.assert-i64-eq
        hashed.evaluations
        (+ before 2)
        "one evaluation per call"))))