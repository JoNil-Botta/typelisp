;# Installed-compiler crypto over the embedded stdlib: the SP 800-38A F.5.6
;# AES-256-CTR vector through `decrypt-controlled` with a never-cancel poll.
(import stdlib.byte_buf)
(import stdlib.crypto_aes256_ctr as ctr)
(import stdlib.crypto_operation_poll as poll)
(import stdlib.crypto_secret as secret)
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

(define (fixed [size : secret.SecretSize] [hex : (& hex str)]) : secret.SecretFixed
  (let
    [raw (hex-bytes hex)]
    (match (secret.fixed-from-bytes size (byte_buf.as-bytes (& raw)))
      [(SecretFixedOk owner) owner]
      [(SecretFixedErr _) (secret.fixed-zero size)])))

(define (never?) : bool
  false)

(define (ctr-vector?) : bool
  (let
    [cipher
      (hex-bytes
        "601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c52b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6")]
    [want
      (hex-bytes
        "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710")]
    (match (ctr.decrypt-controlled
      (fixed
        (secret.Secret32)
        "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4")
      (fixed (secret.Secret16) "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
      (byte_buf.as-bytes (& cipher))
      64
      (& (poll.Callback never?)))
      [(CtrPlaintextOk plaintext)
        (with
          ([owner plaintext secret.close-bytes])
          (match (secret.bytes-from-bytes
            (byte_buf.as-bytes (& want))
            (byte_buf.len (& want)))
            [(SecretBytesOk expected)
              (with
                ([reference expected secret.close-bytes])
                (match (secret.bytes-equal (& owner) (& reference))
                  [(SecretCompareOk true) true]
                  [_ false]))]
            [(SecretBytesErr _) false]))]
      [(CtrErr _) false])))

(define (main) : i64
  (if (ctr-vector?)
    42
    1))