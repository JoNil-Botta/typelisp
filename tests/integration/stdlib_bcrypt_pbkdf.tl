(import stdlib.byte_buf as buf)
(import stdlib.crypto_bcrypt_pbkdf as kdf)
(import stdlib.crypto_secret as secret)
(import stdlib.io)

;; An external consumer of the safe API: derive, copy key ranges into its own
;; secret owners, compare in fixed work, and close everything.
(define (never) : bool
  false)

(define (always) : bool
  true)

(define (hex [text : (& text str)]) : buf.ByteBuf
  (let
    [input (buf.str-as-bytes text)]
    [out (buf.new)]
    [i : i64 0]
    (while (< i (buf.bytes-length input))
      (let
        [a : i64 (cast (buf.bytes-get input i (cast 0 : u8)) : i64)]
        [b : i64 (cast (buf.bytes-get input (+ i 1) (cast 0 : u8)) : i64)]
        (set!
          a
          (if (<= a 57)
            (- a 48)
            (- a 87)))
        (set!
          b
          (if (<= b 57)
            (- b 48)
            (- b 87)))
        (set! out (buf.push out (cast (+ (* a 16) b) : u8))))
      (set! i (+ i 2)))
    out))

(define (owner-from [source : (& source bytes)]) : secret.SecretBytes
  (match (secret.bytes-from-bytes source 1024)
    [(SecretBytesOk value) value]
    [(SecretBytesErr _) (io.panic "secret owner")]))

;: Derive and require the exact expected bytes at `offset` of the key.
(define (expect-range
  [pass : (& bytes)]
  [salt-hex : (& str)]
  [rounds : i64]
  [length : i64]
  [offset : i64]
  [expected-hex : (& str)]) : unit
  (let
    [salt (hex salt-hex)]
    [expected-bytes (hex expected-hex)]
    [count : i64 (buf.bytes-length (buf.as-bytes (& expected-bytes)))]
    [policy (kdf.BcryptPbkdfPolicy 1024 64 64 length 256)]
    (with
      ([owner (owner-from pass) secret.close-bytes]
        [expected
          (owner-from (buf.as-bytes (& expected-bytes)))
          secret.close-bytes]
        [actual
          (match (secret.bytes-new count)
            [(SecretBytesOk value) value]
            [(SecretBytesErr _) (io.panic "sink")])
          secret.close-bytes])
      (match (kdf.derive
        (& owner)
        (buf.as-bytes (& salt))
        rounds
        length
        (& policy)
        never)
        [(BcryptPbkdfErr _) (io.panic "bcrypt_pbkdf failed")]
        [(BcryptPbkdfOk key)
          (with
            ([derived key kdf.close-key])
            (unless
              (= (kdf.key-length (& derived)) length)
              (io.panic "exact key length"))
            (match (kdf.key-copy-range!
              (& derived)
              offset
              (&mut actual)
              0
              count)
              [(SecretErr _) (io.panic "key range copy")]
              [(SecretOk) unit]))])
      (match (secret.bytes-equal (& actual) (& expected))
        [(SecretCompareOk true) unit]
        [_ (io.panic "derived key mismatch")]))))

(define (main) : i64
  (let
    [fixture : String "typelisp bcrypt fixture"]
    [password : String "password"]
    [nul (hex "7061737300776f7264")]
    [salt (hex "73616c74")]
    [hostile (kdf.BcryptPbkdfPolicy 1024 64 4294967295 1024 1024)]
    ;; ssh-keygen -Z aes256-ctr -a 16: 32 AES key bytes then 16 IV bytes.
    (expect-range
      (buf.str-as-bytes (& fixture))
      "7d96d522de69af6d36926c6b928f118d"
      16
      48
      0
      "16cdf19e1fa6dd7c889762547c624cba368a663c9aa3ee3e5b45ead024be3572")
    (expect-range
      (buf.str-as-bytes (& fixture))
      "7d96d522de69af6d36926c6b928f118d"
      16
      48
      32
      "b55cfa77ebaca61a03c5e38c582d2bd2")
    (expect-range
      (buf.str-as-bytes (& password))
      "73616c74"
      5
      100
      0
      "41cf443a37fc728dff41d8af055ceb44dc5c76a1280df1be3898458829d633cd25dd653b694985240e3b5ed46f6b6dedd5ebf6773b4c2d828e51b2e7a19e8a6c12a21a32dafb174202e814cad82e0cfaf7f6fc179b4a4dc3787139587e5109f94812d0a0")
    (expect-range
      (buf.as-bytes (& nul))
      "7361006c74"
      4
      16
      0
      "4ba4ac3925c0e8d7f0cdb6bb1684a56f")
    (with
      ([owner (owner-from (buf.str-as-bytes (& password))) secret.close-bytes])
      (match (kdf.derive
        (& owner)
        (buf.as-bytes (& salt))
        4294967295
        48
        (& hostile)
        never)
        [(BcryptPbkdfErr (BcryptPbkdfWorkLimit 8589934590 1024)) unit]
        [(BcryptPbkdfErr _) (io.panic "hostile rounds reason")]
        [(BcryptPbkdfOk key)
          (kdf.close-key key)
          (io.panic "hostile rounds accepted")])
      (match (kdf.derive
        (& owner)
        (buf.as-bytes (& salt))
        16
        48
        (& hostile)
        always)
        [(BcryptPbkdfErr (BcryptPbkdfCancelled 0)) unit]
        [(BcryptPbkdfErr _) (io.panic "cancellation reason")]
        [(BcryptPbkdfOk key)
          (kdf.close-key key)
          (io.panic "cancelled derivation returned a key")]))
    42))