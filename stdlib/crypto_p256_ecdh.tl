;# P-256 ephemeral key generation and ECDH with cleanup-owned secrets.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_p256 as p)
(import stdlib.crypto_p256_secret as curve)
(import stdlib.crypto_random as random)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_stack_scrub as scrub)
(cfg test (import stdlib.iterator))
(cfg test (import stdlib.test))
(cfg test (import stdlib.io))

;: One private scalar and its uncompressed SEC1 public share.
(defstruct KeyPair
  (:cleanup close-key-pair)
  (scalar curve.PrivateScalar (:owned) (:opaque))
  (share buf.ByteBuf (:opaque)))

;: Key generation fails without returning a partial pair.
(defenum KeyGenError
  (RandomFailure random.CryptoRandomError)
  (RejectionExhausted i64)
  (InvalidAttemptLimit i64)
  (ScalarFailure curve.ScalarError))

;: Owns the key pair on success.
(defenum KeyGenResult
  (:cleanup close-key-gen-result)
  (:must-use)
  (KeyGenOk KeyPair (:owned))
  (KeyGenErr KeyGenError))

;: Aligned scratch so all 32 candidate bytes can be wiped with volatile words.
(defstruct CandidateScratch
  (:repr c)
  (bytes (Array u8 32) (:align 8) (:opaque)))

;: Internal outcome of one complete candidate draw.
(defenum CandidateResult
  (:cleanup close-candidate-result)
  (:must-use)
  (Accepted secret.SecretFixed (:owned))
  (Rejected)
  (DrawFailed KeyGenError))

;: Maximum number of complete 32-byte candidates in one generation.
(define (attempt-limit) : i64
  128)

;: The production build has only the OS-backed source. Test builds may
;: supply a checked host step and a smaller finite attempt limit.
(cfg
  (not test)
  (defenum RandomSource
    (OperatingSystem)))

(cfg
  test
  (defenum RandomSource
    (OperatingSystem)
    (Injected i64 (-> (&mut chunk bytes) random.CryptoRandomHostStep))))

;: Generate a fresh pair using the selected build's randomness policy.
;: Sampling d directly from 1..n-1 gives the same distribution as sampling
;: c from 0..n-2 and adding one (NIST SP 800-56A Rev. 3, 5.6.1.2.2).
(define (generate-from [source : RandomSource]) : KeyGenResult
  (let
    [limit : i64
      (cfg
        test
        (match source
          [(OperatingSystem) (attempt-limit)]
          [(Injected attempts _) attempts])
        (attempt-limit))]
    (when
      (or (< limit 1) (> limit (attempt-limit)))
      (return (KeyGenErr (InvalidAttemptLimit limit))))
    (let
      [sample
        (lambda ([source : RandomSource]) : CandidateResult
          (let
            [result
              ((lambda ([_source : RandomSource]) : CandidateResult
                  (let
                    [candidate (CandidateScratch (make-array u8 32))]
                    [fill
                      (cfg
                        test
                        (match _source
                          [(OperatingSystem)
                            (random.fill-random!
                              (__tl_bytes-mut-view candidate.bytes 0 32))]
                          [(Injected _ step)
                            (random.fill-random-with!
                              (__tl_bytes-mut-view candidate.bytes 0 32)
                              32
                              step)])
                        (random.fill-random!
                          (__tl_bytes-mut-view candidate.bytes 0 32)))]
                    [result
                      (match fill
                        [(ErrFillRandom error)
                          (DrawFailed (RandomFailure error))]
                        [(OkFillRandom)
                          (if (unsafe
                            (curve.canonical?
                              (ptr-cast
                                (ptr-addr-of candidate.bytes)
                                : (Ptr u8))))
                            (match (secret.fixed-from-bytes
                              (secret.Secret32)
                              (__tl_bytes-view candidate.bytes 0 32))
                              [(SecretFixedOk owned) (Accepted owned)]
                              [(SecretFixedErr error)
                                (DrawFailed
                                  (ScalarFailure (curve.StorageError error)))])
                            (Rejected))])]
                    (unsafe
                      (secret.wipe-words!
                        (ptr-cast (ptr-addr-of candidate.bytes) : (MutPtr u64))
                        4))
                    result))
                source)]
            (scrub.tree!)
            result))]
      [attempt : i64 0]
      (while (< attempt limit)
        (set! attempt (+ attempt 1))
        (match (sample source)
          [(Rejected) unit]
          [(DrawFailed error) (return (KeyGenErr error))]
          [(Accepted owned)
            (return
              (match (curve.private-scalar owned)
                [(ScalarErr error) (KeyGenErr (ScalarFailure error))]
                [(ScalarOk scalar)
                  (match (curve.generator-share (& scalar))
                    [(ShareErr error)
                      (curve.close-scalar scalar)
                      (KeyGenErr (ScalarFailure error))]
                    [(ShareOk point)
                      (KeyGenOk
                        (KeyPair scalar (p.public-point-to-bytes point)))])]))]))
      (KeyGenErr (RejectionExhausted limit)))))

;: Generate a fresh pair through the OS provider, with at most 128 draws.
(define (generate) : KeyGenResult
  (generate-from (OperatingSystem)))

;: Borrow the exact public encoding, 0x04 followed by 32-byte X and Y.
(define (public-share [key : (& pair KeyPair)]) : (& pair bytes)
  (buf.as-bytes (& key.share)))

;: Validate the entire SEC1 peer, then write exactly 32 big-endian bytes of
;: shared x into a live Secret32, preserving leading zeros. On failure the
;: pair and sink are unchanged. The caller retains cleanup of the sink.
(define (agree!
  [key : (& KeyPair)]
  [peer : (& bytes)]
  [sink : (&mut secret.SecretFixed)]) : curve.DeriveStatus
  (curve.peer-x! (& key.scalar) peer sink))

(cfg
  test
  (test
    p256-ecdh-retirement
    (let
      [raw (secret.fixed-zero (secret.Secret32))]
      [old raw.handle]
      [data
        (unsafe
          (secret.storage-data old.storage))]
      [g (p.point-generator)]
      [encoded (p.public-point-to-bytes (p.P256PublicPoint g.x g.y))]
      (unsafe
        (ptr-write! (ptr-offset data 31) (cast 1 : u8)))
      (match (curve.private-scalar raw)
        [(ScalarErr _) (io.panic "P-256 retirement fixture scalar")]
        [(ScalarOk scalar)
          (let
            [pair
              (KeyPair
                scalar
                (p.public-point-to-bytes (p.P256PublicPoint g.x g.y)))]
            ;; Move the pair into scoped cleanup, and simulate a scalar fault
            ;; through its retired test handle while the arena is still live.
            (with
              ([moved pair close-key-pair]
                [target
                  (secret.fixed-zero (secret.Secret32))
                  secret.close-fixed]
                [oracle
                  (secret.fixed-zero (secret.Secret32))
                  secret.close-fixed])
              (test.assert-true
                (not
                  (unsafe
                    (secret.storage-live? old.storage old.generation)))
                "transferred input generation retired")
              (match (agree! (& moved) (buf.as-bytes (& encoded)) (&mut target))
                [(DeriveOk) unit]
                [_ (io.panic "P-256 retirement fixture target")])
              (match (agree! (& moved) (buf.as-bytes (& encoded)) (&mut oracle))
                [(DeriveOk) unit]
                [_ (io.panic "P-256 retirement fixture oracle")])
              (unsafe
                (ptr-write! (ptr-offset data 31) (cast 0 : u8)))
              (match (agree! (& moved) (buf.as-bytes (& encoded)) (&mut target))
                [(DeriveErr (UnexpectedInfinity)) unit]
                [_ (io.panic "faulted ECDH result")])
              (match (secret.fixed-equal (& target) (& oracle))
                [(SecretCompareOk same)
                  (test.assert-true same "no partial output")]
                [_ (io.panic "faulted ECDH damaged sink")])
              (unsafe
                (ptr-write! (ptr-offset data 31) (cast 1 : u8)))
              (match (agree! (& moved) (buf.as-bytes (& encoded)) (&mut target))
                [(DeriveOk) unit]
                [_ (io.panic "ECDH fault consumed pair")])))])
      (for [i (iterator.range 0 32)]
        (test.assert-i64-eq
          (cast
            (unsafe
              (ptr-read (ptr-offset data i)))
            : i64)
          0
          "pair cleanup wipes private scalar")))))