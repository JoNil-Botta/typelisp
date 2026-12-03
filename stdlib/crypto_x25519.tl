;# RFC 7748 X25519 for one-use key agreement.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_curve25519_field as fe)
(import stdlib.crypto_random as random)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_stack_scrub as scrub)

;: Live scalar and cached public u-coordinate.
(defstruct Ephemeral
  (:cleanup close-ephemeral)
  (scalar secret.SecretNominal (:owned) (:opaque))
  (share (Array u8 32) (:opaque)))

;: Canonical output bytes. Consumed only into cleanup-owned storage.
(defstruct SharedSecret
  (:cleanup close-shared)
  (value secret.SecretFixed (:owned) (:opaque)))

;: Failures in key generation, storage and peer admission.
(defenum KeyError
  (RandomFailure random.CryptoRandomError)
  (StorageFailure secret.SecretError)
  (WrongLength i64)
  (PeerRejected))

;: Owns a freshly generated ephemeral key on success.
(defenum KeyResult
  (:cleanup close-key-result)
  (:must-use)
  (KeyOk Ephemeral (:owned))
  (KeyErr KeyError))

;: Owns the admitted 32-byte result on success.
(defenum Agreement
  (:cleanup close-agreement)
  (:must-use)
  (Agreed SharedSecret (:owned))
  (AgreementErr KeyError))

;: Clamp the 32-byte draw in place before deriving either output.
(unsafe
  (define (clamp! [data : (MutPtr u8)]) : unit
    (unsafe
      (ptr-write! data (bit-and (ptr-read data) (cast 248 : u8)))
      (let
        [high (ptr-offset data 31)]
        (ptr-write!
          high
          (bit-or (bit-and (ptr-read high) (cast 127 : u8)) (cast 64 : u8)))))))

;: Only this module can pair a borrowed live scalar with an unpublished
;: destination. Whole-type opacity prohibits outside calls taking it by value.
(defstruct Derivation
  (:opaque)
  (:lifetimes key)
  (scalar (& key secret.SecretNominal))
  (out (MutPtr u8)))

;: Exact trusted ranges for scalar, public peer, and unpublished output.
(unsafe
  (define (derive! [op : (Derivation key)] [peer : (& bytes)]) : secret.SecretStatus
    (let
      [ladder!
        ; The unwrapped scalar is visible only to this callback.
        (lambda ([work : fe.FieldWorkspace]
          [extra : (& (Array fe.Tight 4))]
          [scalar : (MutPtr u8)]
          [peer : (MutPtr u8)]
          [out : (MutPtr u8)]) : unit
          (unsafe
            (let
              [x1 (fe.left work)]
              [x2 (fe.right work)]
              [z2 (fe.result-slot work)]
              [x3 (array-ref extra 0)]
              [z3 (array-ref extra 1)]
              [a (array-ref extra 2)]
              [c (array-ref extra 3)]
              [loose (fe.loose-result work)]
              [swap : u64 0]
              [i : i64 254]
              (fe.decode-rfc7748! x1 (ptr-cast peer : (Ptr (Array u8 32))))
              (fe.decode-rfc7748! x3 (ptr-cast peer : (Ptr (Array u8 32))))
              ; The codec at out is scratch until final encoding.
              (secret.wipe-words! (ptr-cast out : (MutPtr u64)) 4)
              (ptr-write! out (cast 1 : u8))
              (fe.decode-rfc7748! x2 (ptr-cast out : (Ptr (Array u8 32))))
              (fe.decode-rfc7748! z3 (ptr-cast out : (Ptr (Array u8 32))))
              (fe.zero! z2)
              (while (>= i 0)
                (let
                  [bit
                    (bit-and
                      (shr
                        (cast (ptr-read (ptr-offset scalar (shr i 3))) : u64)
                        (cast (bit-and i 7) : u64))
                      (cast 1 : u64))]
                  [mask (secret.mask-u64 (bit-xor swap bit))]
                  (fe.swap! mask x2 x3)
                  (fe.swap! mask z2 z3)
                  (set! swap bit)
                  ; A, B and C, D replace the two projective pairs.
                  (fe.add! loose x2 z2)
                  (fe.carry! a loose)
                  (fe.subtract! loose x2 z2)
                  (fe.carry! x2 loose)
                  (fe.add! loose x3 z3)
                  (fe.carry! c loose)
                  (fe.subtract! loose x3 z3)
                  (fe.carry! x3 loose)
                  (fe.multiply! x3 x3 a work)
                  (fe.multiply! c c x2 work)
                  (fe.square! z2 a work)
                  (fe.square! x2 x2 work)
                  ; x3 = (DA+CB)^2, z3 = x1*(DA-CB)^2.
                  (fe.subtract! loose x3 c)
                  (fe.carry! z3 loose)
                  (fe.add! loose x3 c)
                  (fe.carry! x3 loose)
                  (fe.square! x3 x3 work)
                  (fe.square! z3 z3 work)
                  (fe.multiply! z3 x1 z3 work)
                  ; E = AA-BB, x2 = AA*BB, z2 = E*(AA+121665*E).
                  (fe.subtract! loose z2 x2)
                  (fe.carry! a loose)
                  (fe.multiply! x2 z2 x2 work)
                  (fe.multiply-121665! c a)
                  (fe.add! loose z2 c)
                  (fe.carry! z2 loose)
                  (fe.multiply! z2 a z2 work))
                (set! i (- i 1)))
              (fe.swap! (secret.mask-u64 swap) x2 x3)
              (fe.swap! (secret.mask-u64 swap) z2 z3)
              (fe.invert-or-zero! z2 z2 work)
              (fe.multiply! x2 x2 z2 work)
              (fe.encode! (ptr-cast out : (MutPtr (Array u8 32))) x2 work))))]
      (if (!= (buf.bytes-length peer) 32)
        (secret.SecretErr (secret.SecretBadLength (buf.bytes-length peer)))
        (match (unsafe
          (secret.nominal-read-pointer op.scalar 0 32))
          [(SecretReadErr error) (secret.SecretErr error)]
          [(SecretReadOk data)
            (match (secret.bytes-new 1456)
              [(SecretBytesErr error) (secret.SecretErr error)]
              [(SecretBytesOk owned)
                (with
                  ([scratch owned secret.close-bytes])
                  (match (unsafe
                    (secret.bytes-write-pointer (&mut scratch) 0 96))
                    [(SecretWriteErr error) (secret.SecretErr error)]
                    [(SecretWriteOk codecs)
                      (unsafe
                        (secret.copy-secret-range! data codecs 32)
                        (secret.copy-secret-range!
                          (buf.bytes-data peer)
                          (ptr-offset codecs 32)
                          32))
                      (match (unsafe
                        (secret.bytes-set-length! (&mut scratch) 64))
                        [(SecretErr error) (secret.SecretErr error)]
                        [(SecretOk)
                          (match (unsafe
                            (fe.with-secret-field-quad! (&mut scratch) ladder!))
                            [(SecretErr error) (secret.SecretErr error)]
                            [(SecretOk)
                              (unsafe
                                (secret.copy-secret-range!
                                  (ptr-cast (ptr-offset codecs 64) : (Ptr u8))
                                  op.out
                                  32))
                              (secret.SecretOk)])])]))])])))))

;: The temporary is aligned for an exact volatile wipe on every outcome.
(defstruct Draw
  (:repr c)
  (bytes (Array u8 32) (:align 8) (:opaque)))

(cfg
  (not test)
  (defenum Source
    (Os)))

(cfg
  test
  (defenum Source
    (Os)
    (Seed (Array u8 32))
    (Fixture (-> (&mut bytes) random.CryptoRandomHostStep))))

;: Generate with the selected build’s byte source. Production has only the OS source.
(define (generate-from [source : Source]) : KeyResult
  (let
    [result
      ((lambda ([_source : Source]) : KeyResult
          (let
            [sample (Draw (make-array u8 32))]
            [fill
              (cfg
                test
                (match _source
                  [(Os)
                    (random.fill-random!
                      (__tl_bytes-mut-view sample.bytes 0 32))]
                  [(Seed value)
                    (set! sample.bytes value)
                    (random.OkFillRandom)]
                  [(Fixture step)
                    (random.fill-random-with!
                      (__tl_bytes-mut-view sample.bytes 0 32)
                      32
                      step)])
                (random.fill-random! (__tl_bytes-mut-view sample.bytes 0 32)))]
            [result
              (match fill
                [(ErrFillRandom error) (KeyErr (RandomFailure error))]
                [(OkFillRandom)
                  (unsafe
                    (clamp! (ptr-cast (ptr-addr-of sample.bytes) : (MutPtr u8))))
                  (match (secret.fixed-from-bytes
                    (secret.Secret32)
                    (__tl_bytes-view sample.bytes 0 32))
                    [(SecretFixedErr error) (KeyErr (StorageFailure error))]
                    [(SecretFixedOk owned)
                      (match (unsafe
                        (secret.transfer-fixed owned (secret.Secret32)))
                        [(SecretNominalErr error)
                          (KeyErr (StorageFailure error))]
                        [(SecretNominalOk scalar)
                          (let
                            [base (make-array u8 32)]
                            [share (make-array u8 32)]
                            (set! (array-ref base 0) (cast 9 : u8))
                            (match (unsafe
                              (derive!
                                (Derivation
                                  (& scalar)
                                  (ptr-cast (ptr-addr-of share) : (MutPtr u8)))
                                (__tl_bytes-view base 0 32)))
                              [(SecretErr error)
                                (secret.close-nominal scalar)
                                (KeyErr (StorageFailure error))]
                              [(SecretOk) (KeyOk (Ephemeral scalar share))]))])])])]
            (unsafe
              (secret.wipe-words!
                (ptr-cast (ptr-addr-of sample.bytes) : (MutPtr u64))
                4))
            result))
        source)]
    (scrub.tree!)
    result))

;: Generate and clamp one fresh OS draw for this exchange.
(define (generate) : KeyResult
  (generate-from (Os)))

;: Deterministic factory for test vectors. Check length before touching data.
(cfg
  test
  (define (test-key [bytes : (& bytes)]) : KeyResult
    (let
      [n (buf.bytes-length bytes)]
      (if (!= n 32)
        (KeyErr (WrongLength n))
        (let
          [seed (make-array u8 32)]
          [i : i64 0]
          (while (< i 32)
            (set! (array-ref seed i) (buf.bytes-ref bytes i))
            (set! i (+ i 1)))
          (generate-from (Seed seed)))))))

;: The long RFC vector chain needs only one ladder per step. This testing
;: entry accepts the fixture's owned scalar and exact output buffer.
(cfg
  test
  (unsafe
    (define (test-derive!
      [key : (& secret.SecretNominal)]
      [peer : (& bytes)]
      [out : (MutPtr (Array u8 32))]) : secret.SecretStatus
      (unsafe
        (derive! (Derivation key (ptr-cast out : (MutPtr u8))) peer)))))

;: Return the live key's public value.
(define (public-key [key : (& Ephemeral)]) : (Array u8 32)
  key.share)

;: Perform one exchange and retire the consumed key on every outcome,
;: including malformed peer input.
(define (agree [key : Ephemeral] [peer : (& bytes)]) : Agreement
  (let
    [result
      ((lambda ([owned : Ephemeral] [peer : (& bytes)]) : Agreement
          (with
            ([key owned close-ephemeral])
            (let
              [length (buf.bytes-length peer)]
              (if (!= length 32)
                (AgreementErr (WrongLength length))
                (let
                  [value (secret.fixed-zero (secret.Secret32))]
                  (match (unsafe
                    (secret.fixed-write-pointer (&mut value) 0 32))
                    [(SecretWriteErr error)
                      (secret.close-fixed value)
                      (AgreementErr (StorageFailure error))]
                    [(SecretWriteOk out)
                      (let
                        [result
                          (unsafe
                            (derive! (Derivation (& key.scalar) out) peer))]
                        (match result
                          [(SecretErr error)
                            (secret.close-fixed value)
                            (AgreementErr (StorageFailure error))]
                          [(SecretOk)
                            (let
                              [zeros (make-array u8 32)]
                              [difference
                                (unsafe
                                  (secret.difference-bits
                                    (ptr-cast out : (Ptr u8))
                                    (ptr-cast (ptr-addr-of zeros) : (Ptr u8))
                                    32))]
                              (if (= difference (cast 0 : u64))
                                (begin
                                  (secret.close-fixed value)
                                  (AgreementErr (PeerRejected)))
                                (Agreed (SharedSecret value))))]))]))))))
        key
        peer)]
    (scrub.tree!)
    result))

;: Write 32 bytes to a checked range of a live cleanup-owned sink and retire
;: the consumed owner on every outcome.
(define (write-secret!
  [shared : SharedSecret]
  [sink : (&mut secret.SecretBytes)]
  [offset : i64]) : secret.SecretStatus
  (let
    [result
      ((lambda ([owned : SharedSecret]
          [sink : (&mut secret.SecretBytes)]
          [offset : i64]) : secret.SecretStatus
          (with
            ([shared owned close-shared])
            (secret.fixed-copy-range!
              (& shared.value)
              (secret.Secret32)
              0
              sink
              offset
              32)))
        shared
        sink
        offset)]
    (scrub.tree!)
    result))

(cfg test (import stdlib.test))
(cfg test (import stdlib.io))

;: Inspect only live allocations retained in the test arena after cleanup.
(cfg
  test
  (unsafe
    (define (check-retired! [p : (Ptr u8)] [count : i64]) : unit
      (let
        [i : i64 0]
        (while (< i count)
          (test.assert-i64-eq
            (cast
              (unsafe
                (ptr-read (ptr-offset p i)))
              : i64)
            0
            "retired secret")
          (set! i (+ i 1)))))))

(test
  x25519-owned-state
  (let
    [input (make-array u8 33)]
    [mode : i64 0]
    (while (< mode 7)
      (match (test-key (__tl_bytes-view input 0 32))
        [(KeyErr _) (io.panic "test scalar construction")]
        [(KeyOk key)
          (match (unsafe
            (secret.nominal-read-pointer (& key.scalar) 0 32))
            [(SecretReadErr _) (io.panic "test scalar range")]
            [(SecretReadOk old)
              (test.assert-i64-eq
                (cast
                  (unsafe
                    (ptr-read (ptr-offset old 31)))
                  : i64)
                64
                "clamped scalar")
              (cond
                [(= mode 0)
                  (with
                    ([abandoned key close-ephemeral])
                    (public-key (& abandoned))
                    unit)]
                [(< mode 3)
                  (let
                    [n : i64
                      (if (= mode 1)
                        31
                        33)]
                    (match (agree key (__tl_bytes-view input 0 n))
                      [(AgreementErr (WrongLength got))
                        (test.assert-i64-eq got n "peer length")]
                      [_ (io.panic "wrong peer length admitted")]))]
                [(= mode 3)
                  (match (agree key (__tl_bytes-view input 0 32))
                    [(AgreementErr (PeerRejected)) unit]
                    [_ (io.panic "zero peer admitted")])]
                [else
                  (let
                    [peer (public-key (& key))]
                    (match (agree key (__tl_bytes-view peer 0 32))
                      [(AgreementErr _) (io.panic "valid peer rejected")]
                      [(Agreed shared)
                        (match (unsafe
                          (secret.fixed-read-pointer (& shared.value) 0 32))
                          [(SecretReadErr _) (io.panic "shared result missing")]
                          [(SecretReadOk retired)
                            (if (= mode 4)
                              (with ([unused shared close-shared]) unit)
                              (match (secret.bytes-new
                                (if (= mode 5)
                                  31
                                  32))
                                [(SecretBytesErr _) (io.panic "test sink")]
                                [(SecretBytesOk owned)
                                  (with
                                    ([sink owned secret.close-bytes])
                                    (match (write-secret! shared (&mut sink) 0)
                                      [(SecretErr _)
                                        (test.assert-i64-eq
                                          mode
                                          5
                                          "only short sink fails")
                                        (test.assert-i64-eq
                                          (secret.bytes-length (& sink))
                                          0
                                          "failed sink length")]
                                      [(SecretOk)
                                        (test.assert-i64-eq
                                          mode
                                          6
                                          "only full sink succeeds")
                                        (test.assert-i64-eq
                                          (secret.bytes-length (& sink))
                                          32
                                          "successful transfer length")]))]))
                            (unsafe
                              (check-retired! retired 32))])]))])
              (unsafe
                (check-retired! old 32))])])
      (set! mode (+ mode 1)))
    (let
      [n : i64 31]
      (while (<= n 33)
        (match (test-key (__tl_bytes-view input 0 n))
          [(KeyErr (WrongLength got))
            (test.assert-i64-eq got n "scalar length")]
          [_ (io.panic "wrong scalar length admitted")])
        (set! n (+ n 2))))))

(cfg
  test
  (define (partial-draw [out : (&mut bytes)]) : random.CryptoRandomHostStep
    (if (= (buf.bytes-mut-length out) 32)
      (begin
        (buf.bytes-set! out 0 (cast 255 : u8))
        (random.CryptoRandomHostFilled 1))
      (random.CryptoRandomHostFailure (random.CryptoRandomLinuxSystemError 5)))))

(test
  x25519-rng-failure
  (match (generate-from (Fixture partial-draw))
    [(KeyErr (RandomFailure (random.CryptoRandomLinuxSystemError 5))) unit]
    [_ (io.panic "partial draw published a key")]))

;; Early returns from scoped cleanup retire each owner exactly once.
(cfg
  test
  (define (abandon-key [key : Ephemeral]) : i64
    (with ([owned key close-ephemeral]) (return 42))))

(cfg
  test
  (define (abandon-shared [shared : SharedSecret]) : i64
    (with ([owned shared close-shared]) (return 42))))

(test
  x25519-early-return-retires
  (let
    [input (make-array u8 32)]
    (match (test-key (__tl_bytes-view input 0 32))
      [(KeyErr _) (io.panic "test scalar construction")]
      [(KeyOk key)
        (match (unsafe
          (secret.nominal-read-pointer (& key.scalar) 0 32))
          [(SecretReadErr _)
            (close-ephemeral key)
            (io.panic "test scalar range")]
          [(SecretReadOk old)
            (test.assert-i64-eq (abandon-key key) 42 "abandoned key")
            (unsafe
              (check-retired! old 32))])])
    (match (test-key (__tl_bytes-view input 0 32))
      [(KeyErr _) (io.panic "test scalar construction")]
      [(KeyOk key)
        (let
          [peer (public-key (& key))]
          (match (agree key (__tl_bytes-view peer 0 32))
            [(AgreementErr _) (io.panic "valid peer rejected")]
            [(Agreed shared)
              (match (unsafe
                (secret.fixed-read-pointer (& shared.value) 0 32))
                [(SecretReadErr _)
                  (close-shared shared)
                  (io.panic "shared result missing")]
                [(SecretReadOk retired)
                  (test.assert-i64-eq
                    (abandon-shared shared)
                    42
                    "abandoned shared secret")
                  (unsafe
                    (check-retired! retired 32))])]))])))