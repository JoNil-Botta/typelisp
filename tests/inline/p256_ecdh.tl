(import stdlib.crypto_p256_ecdh as ecdh)
(cfg test (import stdlib.byte_buf as buf))
(import stdlib.crypto_secret as secret)
(import stdlib.io)
(cfg test (import stdlib.iterator))
(import stdlib.test)
(cfg test (import stdlib.crypto_random as random))
(cfg test (import stdlib.profile))
(cfg test (import stdlib.string))

(define (require-pair [result : ecdh.KeyGenResult]) : ecdh.KeyPair
  (match result
    [(KeyGenOk pair) pair]
    [(KeyGenErr _) (io.panic "P-256 key generation failed")]))

(define (require-agreement!
  [key : (& ecdh.KeyPair)]
  [peer : (& bytes)]
  [sink : (&mut secret.SecretFixed)]) : unit
  (match (ecdh.agree! key peer sink)
    [(DeriveOk) unit]
    [(DeriveErr _) (io.panic "P-256 agreement failed")]))

(define (equal-secrets
  [a : (& secret.SecretFixed)]
  [b : (& secret.SecretFixed)]) : unit
  (match (secret.fixed-equal a b)
    [(SecretCompareOk equal) (test.assert-true equal "exact shared x")]
    [(SecretCompareErr _) (io.panic "P-256 equality failed")]))

(cfg
  test
  (define (scalar-one) : String
    "0000000000000000000000000000000000000000000000000000000000000001"))

(cfg
  test
  (define scalar-order : String
    "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"))
(cfg
  test
  (define candidate : String
    ""))
(cfg
  test
  (define calls : i64
    0))
(cfg
  test
  (define rejects : i64
    0))
(cfg
  test
  (define fail-at : i64
    0))

(cfg
  test
  (define (hex-byte [text : (& str)] [offset : i64]) : u8
    (let
      [hi : i64 (cast (string.string-ref text (* 2 offset)) : i64)]
      [lo : i64 (cast (string.string-ref text (+ 1 (* 2 offset))) : i64)]
      (cast
        (+
          (*
            16
            (-
              hi
              (if (<= hi 57)
                48
                87)))
          (-
            lo
            (if (<= lo 57)
              48
              87)))
        : u8))))

(cfg
  test
  (define (decode [hex : String]) : buf.ByteBuf
    (let
      [count (/ (string.string-length hex) 2)]
      [out (buf.with-capacity count)]
      (for [i (iterator.range 0 count)]
        (set! out (buf.push out (hex-byte (& hex) i))))
      out)))

(cfg
  test
  (define (configure! [next : String] [rejections : i64] [failure : i64]) : unit
    (set! candidate next)
    (set! calls 0)
    (set! rejects rejections)
    (set! fail-at failure)
    unit))

(cfg
  test
  (define (scripted-step! [out : (&mut bytes)]) : random.CryptoRandomHostStep
    (set! calls (+ calls 1))
    (test.assert-i64-eq (buf.bytes-mut-length out) 32 "complete candidate")
    (for [i (iterator.range 0 32)]
      (test.assert-i64-eq
        (cast (buf.bytes-mut-ref out i) : i64)
        0
        "initial candidate byte")
      (buf.bytes-set!
        out
        i
        (cond
          [(= calls fail-at) (cast 165 : u8)]
          [(> calls rejects) (hex-byte (& candidate) i)]
          [(= calls 1) (cast 0 : u8)]
          [(= calls 2) (hex-byte (& scalar-order) i)]
          [else (cast 255 : u8)])))
    (if (= calls fail-at)
      (random.CryptoRandomHostFailure (random.CryptoRandomLinuxSystemError -5))
      (random.CryptoRandomHostFilled 32))))

(cfg
  test
  (define (partial-step! [out : (&mut bytes)]) : random.CryptoRandomHostStep
    (set! calls (+ calls 1))
    (match calls
      [1
        (test.assert-i64-eq (buf.bytes-mut-length out) 32 "initial request")
        (random.CryptoRandomHostFilled 16)]
      [2
        (test.assert-i64-eq (buf.bytes-mut-length out) 16 "remaining request")
        (random.CryptoRandomHostInterrupted)]
      [3
        (test.assert-i64-eq (buf.bytes-mut-length out) 16 "interrupted request")
        (buf.bytes-set! out 15 (cast 1 : u8))
        (random.CryptoRandomHostFilled 16)]
      [_ (io.panic "extra partial step")])))

(cfg
  test
  (define (expect-share [key : (& pair ecdh.KeyPair)] [encoded : String]) : unit
    (let
      [actual : (& pair bytes) (ecdh.public-share key)]
      [expected (decode encoded)]
      (test.assert-i64-eq (buf.bytes-length actual) 65 "SEC1 length")
      (for [i (iterator.range 0 65)]
        (test.assert-true
          (= (buf.bytes-ref actual i) (buf.ref (& expected) i))
          "SEC1 vector")))))

(cfg
  test
  (define (expect-x [sink : (& secret.SecretFixed)] [x : String]) : unit
    (let
      [expected (decode x)]
      (match (secret.fixed-from-bytes
        (secret.Secret32)
        (buf.as-bytes (& expected)))
        [(SecretFixedOk owned)
          (with
            ([oracle owned secret.close-fixed])
            (equal-secrets sink (& oracle)))]
        [(SecretFixedErr _) (io.panic "invalid ECDH oracle")]))))

(cfg
  test
  (define (check-vector
    [scalar : String]
    [share : String]
    [peer : String]
    [x : String]) : unit
    (configure! scalar 3 0)
    (with
      ([key
          (require-pair (ecdh.generate-from (ecdh.Injected 4 scripted-step!)))
          ecdh.close-key-pair]
        [out (secret.fixed-zero (secret.Secret32)) secret.close-fixed])
      (test.assert-i64-eq calls 4 "zero, n, greater than n, valid")
      (expect-share (& key) share)
      (let
        [encoded (decode peer)]
        (require-agreement! (& key) (buf.as-bytes (& encoded)) (&mut out)))
      (expect-x (& out) x))))

(cfg
  test
  (test
    p256-ecdh-cavp
    ;; NIST KAS_ECC_CDH_PrimitiveTest.txt [P-256], COUNT 0, 1 and 24.
    (begin
      (check-vector
        "7d7dc5f71eb29ddaf80d6214632eeae03d9058af1fb6d22ed80badb62bc1a534"
        "04ead218590119e8876b29146ff89ca61770c4edbbf97d38ce385ed281d8a6b23028af61281fd35e2fa7002523acc85a429cb06ee6648325389f59edfce1405141"
        "04700c48f77f56584c5cc632ca65640db91b6bacce3a4df6b42ce7cc838833d287db71e509e3fd9b060ddb20ba5c51dcc5948d46fbf640dfe0441782cab85fa4ac"
        "46fc62106420ff012e54a434fbdd2d25ccc5852060561e68040dd7778997bd7b")
      (check-vector
        "38f65d6dce47676044d58ce5139582d568f64bb16098d179dbab07741dd5caf5"
        "04119f2f047902782ab0c9e27a54aff5eb9b964829ca99c06b02ddba95b0a3f6d08f52b726664cac366fc98ac7a012b2682cbd962e5acb544671d41b9445704d1d"
        "04809f04289c64348c01515eb03d5ce7ac1a8cb9498f5caa50197e58d43a86a7aeb29d84e811197f25eba8f5194092cb6ff440e26d4421011372461f579271cda3"
        "057d636096cb80b67a8c038c890e887d1adfa4195e9b3ce241c8a778c59cda67")
      (check-vector
        "85a268f9d7772f990c36b42b0a331adc92b5941de0b862d5d89a347cbf8faab0"
        "049cf4b98581ca1779453cc816ff28b4100af56cf1bf2e5bc312d83b6b1b21d3337a5504fcac5231a0d12d658218284868229c844a04a3450d6c7381abe080bf3b"
        "04356c5a444c049a52fee0adeb7e5d82ae5aa83030bfff31bbf8ce2096cf161c4b57d128de8b2a57a094d1a001e572173f96e8866ae352bf29cddaf92fc85b2f92"
        "1e51373bd2c6044c129c436e742a55be2a668a85ae08441b6756445df5493857"))))

(cfg
  test
  (test
    p256-ecdh-largest-scalar
    (check-vector
      "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550"
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296b01cbd1c01e58065711814b583f061e9d431cca994cea1313449bf97c840ae0a"
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
      "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296")))

(cfg
  test
  (test
    p256-ecdh-leading-zero
    ;; Independent OpenSSL fixture for d=0x17b and d=1. Bob's public share
    ;; is also the P-256 generator and Alice's x starts with 0x00.
    (let
      [g
        "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"]
      [alice-share
        "04005543894af3d00ed7d740abdbd75c96b06877b787db5f70eea78b90a8d7c00abb4c85a3d8ea29efaafa24406912dd84d5b14dc32bf656ef6c6bd58a5d943f92"]
      [expected
        "005543894af3d00ed7d740abdbd75c96b06877b787db5f70eea78b90a8d7c00a"]
      (configure!
        "000000000000000000000000000000000000000000000000000000000000017b"
        0
        0)
      (with
        ([alice
            (require-pair (ecdh.generate-from (ecdh.Injected 1 scripted-step!)))
            ecdh.close-key-pair]
          [a (secret.fixed-zero (secret.Secret32)) secret.close-fixed]
          [b (secret.fixed-zero (secret.Secret32)) secret.close-fixed])
        (test.assert-i64-eq calls 1 "first explicit generation")
        (configure! (scalar-one) 0 0)
        (with
          ([bob
              (require-pair
                (ecdh.generate-from (ecdh.Injected 1 partial-step!)))
              ecdh.close-key-pair])
          (test.assert-i64-eq
            calls
            3
            "partial and interruption within one attempt")
          (expect-share (& alice) alice-share)
          (expect-share (& bob) g)
          (require-agreement! (& alice) (ecdh.public-share (& bob)) (&mut a))
          (require-agreement! (& bob) (ecdh.public-share (& alice)) (&mut b))
          (equal-secrets (& a) (& b))
          (expect-x (& a) expected))))))

(cfg
  test
  (define (check-failure [at : i64]) : unit
    (configure! (scalar-one) 3 at)
    (match (ecdh.generate-from (ecdh.Injected 4 scripted-step!))
      [(KeyGenErr (RandomFailure (CryptoRandomLinuxSystemError -5))) unit]
      [(KeyGenErr _) (io.panic "incorrect provider error")]
      [(KeyGenOk pair)
        (ecdh.close-key-pair pair)
        (io.panic "provider failure returned a key")])
    (test.assert-i64-eq calls at "provider failure wins immediately")))

(cfg
  test
  (define (check-exhaustion [limit : i64]) : unit
    (configure! (scalar-one) limit 0)
    (let
      [before (profile.alloc-total)]
      (match (ecdh.generate-from (ecdh.Injected limit scripted-step!))
        [(KeyGenErr (RejectionExhausted count))
          (test.assert-i64-eq count limit "reported exhausted candidates")]
        [(KeyGenErr _) (io.panic "incorrect exhaustion error")]
        [(KeyGenOk pair)
          (ecdh.close-key-pair pair)
          (io.panic "exhaustion returned a key")])
      (test.assert-i64-eq calls limit "no extra host callback")
      (test.assert-i64-eq
        (profile.alloc-total)
        before
        "rejection-only generation allocates nothing"))))

(cfg
  test
  (define (check-invalid-limit [limit : i64]) : unit
    (configure! (scalar-one) 0 0)
    (match (ecdh.generate-from (ecdh.Injected limit scripted-step!))
      [(KeyGenErr (InvalidAttemptLimit rejected))
        (test.assert-i64-eq rejected limit "reported invalid limit")]
      [(KeyGenErr _) (io.panic "incorrect invalid limit error")]
      [(KeyGenOk pair)
        (ecdh.close-key-pair pair)
        (io.panic "invalid limit returned a key")])
    (test.assert-i64-eq calls 0 "invalid limit called RNG")))

(cfg
  test
  (test
    p256-ecdh-random-failures
    (begin
      (check-failure 1)
      (check-failure 4)
      (check-exhaustion 1)
      (check-exhaustion 128)
      (check-invalid-limit 0)
      (check-invalid-limit 129))))