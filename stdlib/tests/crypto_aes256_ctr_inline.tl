(cfg test (import stdlib.atomic))
(cfg test (import stdlib.byte_buf))
(cfg test (import stdlib.crypto_aes256_ctr as ctr))
(cfg test (import stdlib.crypto_aes_core as aes))
(cfg test (import stdlib.crypto_operation_poll as poll))
(cfg test (import stdlib.crypto_secret as secret))
(cfg test (import stdlib.iterator))
(cfg test (import stdlib.string))
(cfg test (import stdlib.test))
(cfg test (import stdlib.tests.crypto_aes_core_inline as vectors))

;; Real OpenSSH private sections (ssh-keygen 10.6p1 ed25519/ecdsa, re-padded
;; 1,2,3,... to the 16-byte aes256-ctr block) encrypted by an independent
;; implementation: `name length key counter plaintext ciphertext` per line.
(cfg
  test
  (include-str payload-lines "stdlib/tests/fixtures/openssh-aes256-ctr/payloads.txt"))

;: NIST SP 800-38A F.5.5/F.5.6 CTR-AES256 material.
(cfg
  test
  (define (nist-key) : String
    "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4"))

;: NIST initial counter block.
(cfg
  test
  (define (nist-counter) : String
    "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"))

;: NIST plaintext blocks 1-4.
(cfg
  test
  (define (nist-plain) : String
    "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710"))

;: NIST ciphertext blocks 1-4.
(cfg
  test
  (define (nist-cipher) : String
    "601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c52b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6"))

;: Blocks remaining before the test cancellation check reports true.
(cfg
  test
  (define cancel-budget : i64
    0))

;: Cancellation checks observed by `cancel-after-budget`.
(cfg
  test
  (define cancel-checks : i64
    0))

;: Report cancellation once the block budget is exhausted.
(cfg
  test
  (define (cancel-after-budget) : bool
    (set! cancel-checks (+ cancel-checks 1))
    (if (= cancel-budget 0)
      true
      (begin
        (set! cancel-budget (- cancel-budget 1))
        false))))

;: Header word `index` of fixture storage (0 state, 1 generation, 2 length).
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

;: Copy a live secret plaintext into a public test buffer.
(cfg
  test
  (define (reveal [owner : (& owner secret.SecretBytes)]) : byte_buf.ByteBuf
    (let
      [length : i64 (secret.bytes-length owner)]
      [result : byte_buf.ByteBuf (byte_buf.new)]
      (match (unsafe
        (secret.bytes-read-pointer owner 0 length))
        [(SecretReadOk data)
          (for [i (iterator.range 0 length)]
            (set!
              result
              (byte_buf.push
                result
                (unsafe
                  (ptr-read (ptr-offset data i))))))]
        [(SecretReadErr _) (test.assert-true false "live plaintext readable")])
      result)))

;: Whether two public buffers hold the same bytes.
(cfg
  test
  (define (same?
    [left : (& left byte_buf.ByteBuf)]
    [right : (& right byte_buf.ByteBuf)]) : bool
    (let
      [a : (& left bytes) (byte_buf.as-bytes left)]
      [b : (& right bytes) (byte_buf.as-bytes right)]
      (and
        (= (byte_buf.bytes-length a) (byte_buf.bytes-length b))
        (all? [i (iterator.range 0 (byte_buf.bytes-length a))]
          (= (byte_buf.bytes-ref a i) (byte_buf.bytes-ref b i)))))))

;: Decrypt public input with hex key/counter; return revealed plaintext.
(cfg
  test
  (define (run-hex
    [key-hex : String]
    [counter-hex : String]
    [input : (& input bytes)]) : byte_buf.ByteBuf
    (match (ctr.decrypt
      (vectors.fixed-hex (secret.Secret32) key-hex)
      (vectors.fixed-hex (secret.Secret16) counter-hex)
      input
      (secret.max-capacity)
      ctr.never-cancelled)
      [(CtrPlaintextOk plaintext)
        (with
          ([owner plaintext secret.close-bytes])
          (test.assert-i64-eq
            (secret.bytes-length (& owner))
            (byte_buf.bytes-length input)
            "exact-length plaintext")
          (reveal (& owner)))]
      [(CtrErr _)
        (test.assert-true false "CTR transform should succeed")
        (byte_buf.new)])))

;: Prefix of `count` bytes of a hex vector.
(cfg
  test
  (define (hex-prefix [text : String] [count : i64]) : byte_buf.ByteBuf
    (let
      [all : byte_buf.ByteBuf (vectors.public-hex text)]
      (byte_buf.from-bytes-range (byte_buf.as-bytes (& all)) 0 count))))

;: Check one vector direction for one prefix length.
(cfg
  test
  (define (vector-prefix
    [input-hex : String]
    [output-hex : String]
    [count : i64]) : unit
    (let
      [input : byte_buf.ByteBuf (hex-prefix input-hex count)]
      [expected : byte_buf.ByteBuf (hex-prefix output-hex count)]
      [actual : byte_buf.ByteBuf
        (run-hex (nist-key) (nist-counter) (byte_buf.as-bytes (& input)))]
      (test.assert-true
        (same? (& actual) (& expected))
        "NIST CTR-AES256 prefix"))))

;: Space-separated field `field` of a fixture line.
(cfg
  test
  (define (field [line : (& line str)] [field : i64]) : String
    (let
      [start : i64 0]
      [index : i64 0]
      (while (< index field)
        (set! start (+ (string.index-of-byte line start (cast 32 : u8)) 1))
        (set! index (+ index 1)))
      (let
        [end : i64 (string.index-of-byte line start (cast 32 : u8))]
        (string.slice
          line
          start
          (if (< end 0)
            (- (string-length line) start)
            (- end start)))))))

;: The `index`th line of the payload fixture.
(cfg
  test
  (define (payload-line [index : i64]) : String
    (let
      [start : i64 0]
      [line : i64 0]
      (while (< line index)
        (set!
          start
          (+ (string.index-of-byte (& payload-lines) start (cast 10 : u8)) 1))
        (set! line (+ line 1)))
      (string.slice
        (& payload-lines)
        start
        (- (string.index-of-byte (& payload-lines) start (cast 10 : u8)) start)))))

;: Big-endian counter `base + j` modulo 2^128, computed independently.
(cfg
  test
  (define (counter-plus [base : (& base byte_buf.ByteBuf)] [j : i64]) : byte_buf.ByteBuf
    (let
      [digits : (Array i64 16) (make-array i64 16)]
      [carry : i64 j]
      [result : byte_buf.ByteBuf (byte_buf.new)]
      [index : i64 15]
      (while (>= index 0)
        (let
          [sum : i64
            (+
              (cast (byte_buf.bytes-ref (byte_buf.as-bytes base) index) : i64)
              carry)]
          (set! (array-ref digits index) (% sum 256))
          (set! carry (/ sum 256)))
        (set! index (- index 1)))
      (for [i (iterator.range 0 16)]
        (set! result (byte_buf.push result (cast (array-ref digits i) : u8))))
      result)))

;: Independent single-block route: keystream block for counter `base + j`.
(cfg
  test
  (define (keystream-block
    [schedule : (& schedule aes.Aes256Schedule)]
    [base : (& base byte_buf.ByteBuf)]
    [j : i64]) : byte_buf.ByteBuf
    (let
      [counter-bytes : byte_buf.ByteBuf (counter-plus base j)]
      (match (secret.fixed-from-bytes
        (secret.Secret16)
        (byte_buf.as-bytes (& counter-bytes)))
        [(SecretFixedOk counter)
          (with
            ([source counter secret.close-fixed]
              [output (secret.fixed-zero (secret.Secret16)) secret.close-fixed])
            (match (aes.encrypt-256! schedule (& source) (&mut output))
              [(AesOk) unit]
              [(AesErr _) (test.assert-true false "single AES block")])
            (let
              [result : byte_buf.ByteBuf (byte_buf.new)]
              (match (unsafe
                (secret.fixed-read-pointer (& output) 0 16))
                [(SecretReadOk data)
                  (for [i (iterator.range 0 16)]
                    (set!
                      result
                      (byte_buf.push
                        result
                        (unsafe
                          (ptr-read (ptr-offset data i))))))]
                [(SecretReadErr _) unit])
              result))]
        [(SecretFixedErr _) (byte_buf.new)]))))

;: Expect a public error and that no plaintext allocation happened.
(cfg
  test
  (define (expect-error [result : ctr.CtrResult] [message : String]) : ctr.CtrError
    (match result
      [(CtrErr error) error]
      [(CtrPlaintextOk plaintext)
        (secret.close-bytes plaintext)
        (test.assert-true false message)
        (ctr.CtrInvalidLimit 0)])))

(cfg
  test
  (test
    aes256-ctr-nist-f55-f56-and-partial-lengths
    (for [count (iterator.range 0 65)]
      (vector-prefix (nist-plain) (nist-cipher) count)
      (vector-prefix (nist-cipher) (nist-plain) count))))

(cfg
  test
  (test
    aes256-ctr-counter-wraps-from-all-ones
    (let
      [plain : byte_buf.ByteBuf (hex-prefix (nist-plain) 40)]
      [expected : byte_buf.ByteBuf
        (vectors.public-hex
          "50fd97c3e61abb4873fb78df1e8e77e64b457cd68accda4a89fa236c06bf2605a1dd021ba826fb0a")]
      [actual : byte_buf.ByteBuf
        (run-hex
          (nist-key)
          "ffffffffffffffffffffffffffffffff"
          (byte_buf.as-bytes (& plain)))]
      (test.assert-true
        (same? (& actual) (& expected))
        "ff..ff then 00..00 counter blocks"))))

(cfg
  test
  (test
    aes256-ctr-increment-carries-through-every-byte
    (for [trailing (iterator.range 0 17)]
      (let
        [counter : (Array u8 16) (make-array u8 16)]
        (for [i (iterator.range 0 16)]
          (set!
            (array-ref counter i)
            (if (>= i (- 16 trailing))
              (cast 255 : u8)
              (cast (+ i 1) : u8))))
        (unsafe
          (ctr.increment-counter!
            (ptr-cast (ptr-addr-of counter) : (MutPtr u8))))
        (for [i (iterator.range 0 16)]
          (test.assert-i64-eq
            (cast (array-ref counter i) : i64)
            (cond
              [(>= i (- 16 trailing)) 0]
              [(= i (- 15 trailing)) (+ i 2)]
              [else (+ i 1)])
            "big-endian carry position"))))))

(cfg
  test
  (test
    aes256-ctr-openssh-private-payload-fixtures
    (for [index (iterator.range 0 2)]
      (let
        [line : String (payload-line index)]
        [plain : byte_buf.ByteBuf (vectors.public-hex (field (& line) 4))]
        [cipher : byte_buf.ByteBuf (vectors.public-hex (field (& line) 5))]
        [actual : byte_buf.ByteBuf
          (run-hex
            (field (& line) 2)
            (field (& line) 3)
            (byte_buf.as-bytes (& cipher)))]
        (let
          [actual-length : String
            (string.int->string (byte_buf.len (& cipher)))]
          [fixture-length : String (field (& line) 1)]
          (test.assert-true
            (string.eq (& actual-length) (& fixture-length))
            "fixture length"))
        (test.assert-i64-eq
          (% (byte_buf.len (& cipher)) 16)
          0
          "block-aligned envelope")
        (test.assert-true
          (same? (& actual) (& plain))
          "OpenSSH private section")))))

(cfg
  test
  (test
    aes256-ctr-large-input-matches-block-route-and-round-trips
    (let
      [length : i64 4099]
      [plain : byte_buf.ByteBuf (byte_buf.new)]
      [base : byte_buf.ByteBuf (vectors.public-hex (nist-counter))]
      (for [i (iterator.range 0 length)]
        (set! plain (byte_buf.push plain (cast (% (* i 31) 251) : u8))))
      (let
        [once : byte_buf.ByteBuf
          (run-hex (nist-key) (nist-counter) (byte_buf.as-bytes (& plain)))]
        [twice : byte_buf.ByteBuf
          (run-hex (nist-key) (nist-counter) (byte_buf.as-bytes (& once)))]
        (test.assert-true
          (same? (& twice) (& plain))
          "applying the transform twice restores input")
        (match (aes.new-256 (vectors.fixed-hex (secret.Secret32) (nist-key)))
          [(Aes256Ok schedule)
            (with
              ([live schedule aes.close-256])
              (let
                [ok : bool true]
                (for [j (iterator.range 0 (/ (+ length 15) 16))]
                  (let
                    [stream : byte_buf.ByteBuf
                      (keystream-block (& live) (& base) j)]
                    (for [k (iterator.range 0 16)]
                      (let
                        [offset : i64 (+ (* j 16) k)]
                        (when
                          (and
                            (< offset length)
                            (!=
                              (byte_buf.bytes-ref
                                (byte_buf.as-bytes (& once))
                                offset)
                              (bit-xor
                                (byte_buf.bytes-ref
                                  (byte_buf.as-bytes (& plain))
                                  offset)
                                (byte_buf.bytes-ref
                                  (byte_buf.as-bytes (& stream))
                                  k))))
                          (set! ok false))))))
                (test.assert-true ok "every block matches AES(counter + j)")))]
          [(Aes256Err _) (test.assert-true false "reference schedule")])))))

(cfg
  test
  (test
    aes256-ctr-empty-input-consumes-owners-without-aes
    (let
      [key : secret.SecretFixed
        (vectors.fixed-hex (secret.Secret32) (nist-key))]
      [counter : secret.SecretFixed
        (vectors.fixed-hex (secret.Secret16) (nist-counter))]
      [key-storage : (MutPtr secret.SecretStorage) key.handle.storage]
      [counter-storage : (MutPtr secret.SecretStorage) counter.handle.storage]
      [empty : byte_buf.ByteBuf (byte_buf.new)]
      [blocks : i64 ctr.keystream-blocks]
      (match (ctr.decrypt
        key
        counter
        (byte_buf.as-bytes (& empty))
        0
        ctr.never-cancelled)
        [(CtrPlaintextOk plaintext)
          (test.assert-i64-eq
            (secret.bytes-length (& plaintext))
            0
            "live empty plaintext")
          (test.assert-true
            (= (header-word plaintext.handle.storage 0) (secret.state-live))
            "empty result is live")
          (secret.close-bytes plaintext)]
        [(CtrErr _) (test.assert-true false "empty input succeeds")])
      (test.assert-i64-eq
        ctr.keystream-blocks
        blocks
        "no keystream for empty input")
      (test.assert-true (wiped? key-storage 32) "empty call wipes key")
      (test.assert-true (wiped? counter-storage 16) "empty call wipes counter"))))

(cfg
  test
  (test
    aes256-ctr-success-transfers-live-output-and-wipes-inputs
    (let
      [key : secret.SecretFixed
        (vectors.fixed-hex (secret.Secret32) (nist-key))]
      [counter : secret.SecretFixed
        (vectors.fixed-hex (secret.Secret16) (nist-counter))]
      [key-storage : (MutPtr secret.SecretStorage) key.handle.storage]
      [counter-storage : (MutPtr secret.SecretStorage) counter.handle.storage]
      [cipher : byte_buf.ByteBuf (vectors.public-hex (nist-cipher))]
      (match (ctr.decrypt
        key
        counter
        (byte_buf.as-bytes (& cipher))
        64
        ctr.never-cancelled)
        [(CtrPlaintextOk plaintext)
          (let
            [storage : (MutPtr secret.SecretStorage) plaintext.handle.storage]
            (test.assert-true
              (= storage ctr.last-output)
              "result is the fresh allocation")
            (test.assert-i64-eq
              (secret.bytes-length (& plaintext))
              64
              "live exact length")
            (secret.close-bytes plaintext)
            (test.assert-true
              (wiped? storage 64)
              "owner wipes plaintext on close"))]
        [(CtrErr _) (test.assert-true false "NIST decrypt")])
      (test.assert-true (wiped? key-storage 32) "key consumed and wiped")
      (test.assert-true
        (wiped? counter-storage 16)
        "counter consumed and wiped"))))

(cfg
  test
  (test
    aes256-ctr-cancellation-wipes-partial-output
    (let
      [key : secret.SecretFixed
        (vectors.fixed-hex (secret.Secret32) (nist-key))]
      [counter : secret.SecretFixed
        (vectors.fixed-hex (secret.Secret16) (nist-counter))]
      [key-storage : (MutPtr secret.SecretStorage) key.handle.storage]
      [counter-storage : (MutPtr secret.SecretStorage) counter.handle.storage]
      [cipher : byte_buf.ByteBuf (vectors.public-hex (nist-cipher))]
      [blocks : i64 ctr.keystream-blocks]
      (set! cancel-budget 2)
      (set! cancel-checks 0)
      (match (expect-error
        (ctr.decrypt
          key
          counter
          (byte_buf.as-bytes (& cipher))
          64
          cancel-after-budget)
        "cancelled call publishes no plaintext")
        [(CtrCancelled 2) unit]
        [_ (test.assert-true false "cancellation after two blocks")])
      (test.assert-i64-eq cancel-checks 3 "one check before each started block")
      (test.assert-i64-eq
        ctr.keystream-blocks
        (+ blocks 2)
        "no block after cancellation")
      (test.assert-true (wiped? ctr.last-output 64) "partial output wiped")
      (test.assert-true (wiped? key-storage 32) "cancelled call wipes key")
      (test.assert-true
        (wiped? counter-storage 16)
        "cancelled call wipes counter"))))

(cfg
  test
  (define (cancel-after-two-blocks
    [state : (& atomic.AtomicI64Buffer)]
    [deadline : i64]) : poll.Status
    (when
      (>= (atomic.atomic-i64-fetch-add! state 1 1) 2)
      (atomic.atomic-i64-store! state 0 1))
    (poll.check-deadline state deadline)))

(cfg
  test
  (test
    aes256-ctr-borrowed-cancellation
    (let
      [first (atomic.i64-buffer 2)]
      [second (atomic.i64-buffer 2)]
      [cancelled
        (poll.Borrowed (& first) 9223372036854775807 cancel-after-two-blocks)]
      [live (poll.until (& second) 9223372036854775807)]
      [cipher (vectors.public-hex (nist-cipher))]
      [blocks ctr.keystream-blocks]
      (match (expect-error
        (ctr.decrypt-controlled
          (vectors.fixed-hex (secret.Secret32) (nist-key))
          (vectors.fixed-hex (secret.Secret16) (nist-counter))
          (byte_buf.as-bytes (& cipher))
          64
          (& cancelled))
        "cancelled call publishes no plaintext")
        [(CtrCancelled 2) unit]
        [_ (test.assert-true false "lost in-progress cancellation")])
      (test.assert-i64-eq
        ctr.keystream-blocks
        (+ blocks 2)
        "stopped after two blocks")
      (test.assert-true (wiped? ctr.last-output 64) "cancelled output wiped")
      (match (ctr.decrypt-controlled
        (vectors.fixed-hex (secret.Secret32) (nist-key))
        (vectors.fixed-hex (secret.Secret16) (nist-counter))
        (byte_buf.as-bytes (& cipher))
        64
        (& live))
        [(CtrPlaintextOk plain) (secret.close-bytes plain)]
        [(CtrErr _) (test.assert-true false "independent control remains live")]))))

(cfg
  test
  (test
    aes256-ctr-preflight-rejects-before-secret-work
    (let
      [cipher : byte_buf.ByteBuf (vectors.public-hex (nist-cipher))]
      [input : (& cipher bytes) (byte_buf.as-bytes (& cipher))]
      [blocks : i64 ctr.keystream-blocks]
      [marker : (MutPtr secret.SecretStorage) ctr.last-output]
      (match (expect-error
        (ctr.decrypt
          (secret.fixed-zero (secret.Secret32))
          (secret.fixed-zero (secret.Secret16))
          input
          -1
          ctr.never-cancelled)
        "negative limit")
        [(CtrInvalidLimit -1) unit]
        [_ (test.assert-true false "negative limit error")])
      (match (expect-error
        (ctr.decrypt
          (secret.fixed-zero (secret.Secret32))
          (secret.fixed-zero (secret.Secret16))
          input
          65537
          ctr.never-cancelled)
        "limit above secret capacity")
        [(CtrInvalidLimit 65537) unit]
        [_ (test.assert-true false "oversized limit error")])
      (match (expect-error
        (ctr.decrypt
          (secret.fixed-zero (secret.Secret32))
          (secret.fixed-zero (secret.Secret16))
          input
          63
          ctr.never-cancelled)
        "over limit")
        [(CtrLength 64 63) unit]
        [_ (test.assert-true false "over-limit error")])
      (let
        [short-key : secret.SecretFixed (secret.fixed-zero (secret.Secret16))]
        [counter : secret.SecretFixed (secret.fixed-zero (secret.Secret16))]
        [short-storage : (MutPtr secret.SecretStorage) short-key.handle.storage]
        [counter-storage : (MutPtr secret.SecretStorage) counter.handle.storage]
        (match (expect-error
          (ctr.decrypt short-key counter input 64 ctr.never-cancelled)
          "16-byte key")
          [(CtrKey (SecretLengthMismatch 32 16)) unit]
          [_ (test.assert-true false "short key error")])
        (test.assert-true
          (wiped? short-storage 16)
          "rejected key still consumed")
        (test.assert-true
          (wiped? counter-storage 16)
          "counter consumed on key rejection"))
      (match (expect-error
        (ctr.decrypt
          (secret.fixed-zero (secret.Secret32))
          (secret.fixed-zero (secret.Secret32))
          input
          64
          ctr.never-cancelled)
        "32-byte counter")
        [(CtrCounter (SecretLengthMismatch 16 32)) unit]
        [_ (test.assert-true false "wide counter error")])
      (let
        [key : secret.SecretFixed (secret.fixed-zero (secret.Secret32))]
        [stale : secret.SecretFixed
          (unsafe
            (secret.SecretFixed
              (secret.SecretHandle
                key.handle.storage
                (+ key.handle.generation 1))))]
        (match (expect-error
          (ctr.decrypt
            stale
            (secret.fixed-zero (secret.Secret16))
            input
            64
            ctr.never-cancelled)
          "stale key")
          [(CtrKey (SecretClosed)) unit]
          [_ (test.assert-true false "stale key error")])
        (test.assert-i64-eq
          (secret.fixed-length (& key))
          32
          "stale handle cannot close live key")
        (secret.close-fixed key))
      (test.assert-true
        (= ctr.last-output marker)
        "no plaintext allocation on rejection")
      (test.assert-i64-eq
        ctr.keystream-blocks
        blocks
        "no keystream on rejection"))))