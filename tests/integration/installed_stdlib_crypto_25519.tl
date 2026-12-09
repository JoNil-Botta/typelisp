;# Installed-compiler Curve25519 over the embedded stdlib: RFC 8032 TEST 1
;# signed from its seed by `crypto_ed25519` and checked against the expected
;# signature and strict-v1 verification, and an X25519 exchange between two
;# fresh OS keys of `crypto_x25519` that agrees on one shared secret.
(import stdlib.byte_buf)
(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_x25519 as x)
(import stdlib.iterator)
(import stdlib.string)

(define (hex-bytes [hex : (& hex str)]) : byte_buf.ByteBuf
  (let
    [out (byte_buf.new)]
    [index : i64 0]
    (while (< (+ index 1) (string.string-length hex))
      (let
        [high (string.string-ref hex index)]
        [low (string.string-ref hex (+ index 1))]
        (set!
          out
          (byte_buf.push out (cast (+ (* 16 (nibble high)) (nibble low)) : u8)))
        (set! index (+ index 2))))
    out))

(define (nibble [value : char]) : i64
  (if (<= value '9')
    (- (cast value : i64) 48)
    (- (cast value : i64) 87)))

(define (same-64? [got : (Array u8 64)] [want : (& want byte_buf.ByteBuf)]) : bool
  (let
    [same : bool (= (byte_buf.len want) 64)]
    (for [index (iterator.range 0 64)]
      (when
        (!= (array-ref got index) (byte_buf.get want index 0))
        (set! same false)))
    same))

(define (verified?
  [key : (& bytes)]
  [message : (& bytes)]
  [signature : (& bytes)]) : bool
  (match (ed.public-key-parse key)
    [(Ed25519KeyErr _) false]
    [(Ed25519KeyOk parsed)
      (match (ed.verify parsed message signature)
        [(Ed25519Valid) true]
        [_ false])]))

(define (ed25519-vector?) : bool
  (let
    [message (byte_buf.new)]
    [seed
      (hex-bytes
        "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")]
    [key
      (hex-bytes
        "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")]
    [want
      (hex-bytes
        "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")]
    (match (secret.fixed-from-bytes
      (secret.Secret32)
      (byte_buf.as-bytes (& seed)))
      [(SecretFixedErr _) false]
      [(SecretFixedOk owned)
        (match (ed.signer-from-seed owned)
          [(Ed25519SignerErr _) false]
          [(Ed25519SignerOk signer)
            (with
              ([live signer ed.close-signer])
              (match (ed.sign (&mut live) (byte_buf.as-bytes (& message)))
                [(Ed25519SignErr _) false]
                [(Ed25519Signed got)
                  (and
                    (same-64? got (& want))
                    (verified?
                      (byte_buf.as-bytes (& key))
                      (byte_buf.as-bytes (& message))
                      (__tl_bytes-view got 0 64)))]))])])))

(define (shared-equal? [first : x.SharedSecret] [second : x.SharedSecret]) : bool
  (match (secret.bytes-new 64)
    [(SecretBytesErr _)
      (x.close-shared first)
      (x.close-shared second)
      false]
    [(SecretBytesOk owned)
      (with
        ([sink owned secret.close-bytes])
        (match (x.write-secret! first (&mut sink) 0)
          [(SecretErr _)
            (x.close-shared second)
            false]
          [(SecretOk)
            (match (x.write-secret! second (&mut sink) 32)
              [(SecretErr _) false]
              [(SecretOk)
                (match (unsafe
                  (secret.bytes-read-pointer (& sink) 0 64))
                  [(SecretReadErr _) false]
                  [(SecretReadOk data)
                    (=
                      (unsafe
                        (secret.difference-bits data (ptr-offset data 32) 32))
                      (cast 0 : u64))])])]))]))

(define (x25519-exchange?) : bool
  (match (x.generate)
    [(KeyErr _) false]
    [(KeyOk alice)
      (match (x.generate)
        [(KeyErr _)
          (x.close-ephemeral alice)
          false]
        [(KeyOk bob)
          (let
            [a (x.public-key (& alice))]
            [b (x.public-key (& bob))]
            (match (x.agree alice (__tl_bytes-view b 0 32))
              [(AgreementErr _)
                (x.close-ephemeral bob)
                false]
              [(Agreed first)
                (match (x.agree bob (__tl_bytes-view a 0 32))
                  [(AgreementErr _)
                    (x.close-shared first)
                    false]
                  [(Agreed second) (shared-equal? first second)])]))])]))

(define (main) : i64
  (if (and (ed25519-vector?) (x25519-exchange?))
    42
    1))