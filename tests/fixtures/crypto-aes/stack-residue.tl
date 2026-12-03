(import stdlib.crypto_aes_core as aes)
(import stdlib.crypto_aes128_gcm as gcm)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_p256 as p)
(import stdlib.crypto_p256_secret as curve)
(cfg test (import stdlib.crypto_p256_ecdh as ecdh))
(cfg test (import stdlib.crypto_random as random))
(import stdlib.byte_buf as buf)
(import stdlib.test)
(cfg test (import stdlib.iterator))

;: Public probe phase; the assembly harness uses it to isolate every boundary.
(define probe-phase : i64
  0)

;: Actual typed setup roots retain both variants under both target ABIs.
(define (setup-128 [key : secret.SecretFixed])
  (:export-symbol "scrub_aes128_setup") : aes.Aes128Result
  (aes.new-128 key))

;: Independent AES-256 construction uses the same shared reclaim mechanism.
(define (setup-256 [key : secret.SecretFixed])
  (:export-symbol "scrub_aes256_setup") : aes.Aes256Result
  (aes.new-256 key))

;: Both public block variants must visit the retained block scrub.
(define (blocks) : unit
  (with
    ([source (secret.fixed-zero (secret.Secret16)) secret.close-fixed]
      [destination (secret.fixed-zero (secret.Secret16)) secret.close-fixed])
    (set! probe-phase 1)
    (match (setup-128 (secret.fixed-zero (secret.Secret16)))
      [(Aes128Ok schedule)
        (with
          ([live schedule aes.close-128])
          (set! probe-phase 2)
          (match (aes.encrypt-128! (& live) (& source) (&mut destination))
            [(AesOk) unit]
            [_ (test.assert-true false "AES-128 residue probe")]))]
      [_ (test.assert-true false "AES-128 setup residue probe")])
    (set! probe-phase 3)
    (match (setup-256 (secret.fixed-zero (secret.Secret32)))
      [(Aes256Ok schedule)
        (with
          ([live schedule aes.close-256])
          (set! probe-phase 4)
          (match (aes.encrypt-256! (& live) (& source) (&mut destination))
            [(AesOk) unit]
            [_ (test.assert-true false "AES-256 residue probe")]))]
      [_ (test.assert-true false "AES-256 setup residue probe")])))

;: Exercise GCM setup, seal, successful open and authentication-failure cleanup.
(define (records) : unit
  (let
    [nonce : gcm.GcmNonce (gcm.GcmNonce (make-array u8 12))]
    [message : String "0123456789abcdefg"]
    [input : (& message bytes) (buf.str-as-bytes (& message))]
    (set! probe-phase 5)
    (match (gcm.new (secret.fixed-zero (secret.Secret16)))
      [(GcmKeyOk key)
        (with
          ([owner key gcm.close])
          (set! probe-phase 6)
          (match (gcm.seal (& owner) (& nonce) input input)
            [(GcmSealOk sealed)
              (set! probe-phase 7)
              (match (gcm.open
                (& owner)
                (& nonce)
                input
                (buf.as-bytes (& sealed.ciphertext))
                (& sealed.tag))
                [(GcmOpenOk plain)
                  (test.assert-i64-eq
                    (buf.len (& plain))
                    17
                    "open residue probe")]
                [_ (test.assert-true false "open residue probe")])
              (let
                [bad : gcm.GcmTag sealed.tag]
                (set!
                  (array-ref bad.octets 0)
                  (bit-xor (array-ref bad.octets 0) (cast 1 : u8)))
                (set! probe-phase 8)
                (match (gcm.open
                  (& owner)
                  (& nonce)
                  input
                  (buf.as-bytes (& sealed.ciphertext))
                  (& bad))
                  [(GcmOpenErr (GcmAuthentication)) unit]
                  [_ (test.assert-true false "bad-tag residue probe")]))]
            [_ (test.assert-true false "seal residue probe")]))]
      [_ (test.assert-true false "key residue probe")])))

;; Each typed call must visit exactly one scrub, including early exits and
;; failures after the full secret schedule. Inject zero after validation to
;; reach the otherwise unreachable infinity cases.
(define (p256) : unit
  (let
    [zero (secret.fixed-zero (secret.Secret32))]
    [one (secret.fixed-zero (secret.Secret32))]
    [storage one.handle.storage]
    [g (p.point-generator)]
    [encoded (p.public-point-to-bytes (p.P256PublicPoint g.x g.y))]
    [empty (buf.new)]
    (set! probe-phase 9)
    (match (curve.construct (secret.SecretTransferInput zero))
      [(ScalarErr (InvalidScalar)) unit]
      [(ScalarOk unexpected)
        (curve.close-scalar unexpected)
        (test.assert-true false "zero scalar")]
      [_ (test.assert-true false "zero scalar")])
    (unsafe
      (ptr-write! (ptr-offset (secret.storage-data storage) 31) (cast 1 : u8)))
    (set! probe-phase 10)
    (match (curve.private-scalar one)
      [(ScalarErr _) (test.assert-true false "scalar one")]
      [(ScalarOk owned)
        (with
          ([key owned curve.close-scalar]
            [sink (secret.fixed-zero (secret.Secret32)) secret.close-fixed])
          (set! probe-phase 11)
          (match (curve.generator-share (& key))
            [(ShareOk _) unit]
            [_ (test.assert-true false "generator share")])
          (set! probe-phase 12)
          (match (curve.peer-x! (& key) (buf.as-bytes (& encoded)) (&mut sink))
            [(DeriveOk) unit]
            [_ (test.assert-true false "peer x")])
          (set! probe-phase 13)
          (match (curve.peer-x! (& key) (buf.as-bytes (& empty)) (&mut sink))
            [(DeriveErr (InvalidPoint _)) unit]
            [_ (test.assert-true false "empty peer")])
          (unsafe
            (ptr-write!
              (ptr-offset (secret.storage-data storage) 31)
              (cast 0 : u8)))
          (set! probe-phase 14)
          (match (curve.generator-share (& key))
            [(ShareErr (UnexpectedInfinity)) unit]
            [_ (test.assert-true false "faulted generator")])
          (set! probe-phase 15)
          (match (curve.peer-x! (& key) (buf.as-bytes (& encoded)) (&mut sink))
            [(DeriveErr (UnexpectedInfinity)) unit]
            [_ (test.assert-true false "faulted peer")]))])))

;; Exercise the retired candidate frame on rejection and on a host failure
;; after a write. Successful agreement uses the existing P-256 peer phase.
(cfg
  test
  (define (ecdh-reject [out : (&mut bytes)]) : random.CryptoRandomHostStep
    (for [i (iterator.range 0 32)]
      (buf.bytes-set! out i (cast 255 : u8)))
    (random.CryptoRandomHostFilled 32)))

(cfg
  test
  (define (ecdh-fail [out : (&mut bytes)]) : random.CryptoRandomHostStep
    (buf.bytes-set! out 0 (cast 165 : u8))
    (random.CryptoRandomHostFailure (random.CryptoRandomLinuxSystemError -5))))

(cfg
  test
  (define (ecdh-candidates) : unit
    (set! probe-phase 16)
    (match (ecdh.generate-from (ecdh.Injected 1 ecdh-reject))
      [(KeyGenErr (RejectionExhausted 1)) unit]
      [(KeyGenErr _) (test.assert-true false "candidate rejection")]
      [(KeyGenOk pair)
        (ecdh.close-key-pair pair)
        (test.assert-true false "key from rejected candidate")])
    (set! probe-phase 17)
    (match (ecdh.generate-from (ecdh.Injected 1 ecdh-fail))
      [(KeyGenErr (RandomFailure (CryptoRandomLinuxSystemError -5))) unit]
      [(KeyGenErr _) (test.assert-true false "candidate provider failure")]
      [(KeyGenOk pair)
        (ecdh.close-key-pair pair)
        (test.assert-true false "key from provider failure")])))

(define (main) : i64
  (cfg test (ecdh-candidates) unit)
  (p256)
  (blocks)
  (records)
  ;; The assembly harness reads this cell (and nothing in the program does), so
  ;; the program has to name it too: a global no instruction reads is provably
  ;; unobservable inside the module and the optimizer drops its stores.
  (if (= probe-phase 0)
    1
    42))