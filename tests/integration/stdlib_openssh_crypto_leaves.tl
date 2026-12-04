;; Production-build (no test cfg) coverage of the two OpenSSH crypto leaves:
;; hashed known_hosts HMAC-SHA1 and aes256-ctr private-section decryption.
(import stdlib.base64)
(import stdlib.byte_buf)
(import stdlib.crypto_aes256_ctr as ctr)
(import stdlib.crypto_known_hosts_hmac_sha1 as hashed)
(import stdlib.crypto_secret as secret)
(import stdlib.ssh_known_hosts_parse as known)

;: Decode one canonical base64 field into an exact 20-byte owner.
(define (decode-20 [text : String]) : secret.SecretFixed
  (match (base64.decode (byte_buf.str-as-bytes (& text)) 20)
    [(Base64DecodeOk raw)
      (match (secret.fixed-from-bytes
        (secret.Secret20)
        (byte_buf.as-bytes (& raw)))
        [(SecretFixedOk owner) owner]
        [(SecretFixedErr _) (secret.fixed-zero (secret.Secret20))])]
    [(Base64DecodeErr _) (secret.fixed-zero (secret.Secret20))]))

;: Whether one OpenSSH-pinned selector matches `host`/`port`; 1 on agreement.
(define (selector
  [host : String]
  [ipv6 : bool]
  [port : i64]
  [hash : String]
  [want : bool]) : i64
  (let
    [limits : known.KnownHostsLimits (known.default-limits)]
    [who : known.KnownHostsIdentity
      (known.KnownHostsIdentity
        host
        (if ipv6
          (known.KnownHostsHostIpv6)
          (known.KnownHostsHostName))
        port)]
    (with
      ([salt (decode-20 "AAECAwQFBgcICQoLDA0ODxAREhM=") secret.close-fixed]
        [expected (decode-20 hash) secret.close-fixed])
      (match (hashed.matches (& who) (& limits) (& salt) (& expected))
        [(KnownHostsHashMatch value)
          (if (= value want)
            1
            0)]
        [(KnownHostsHashErr _) 0]))))

;: Public lowercase hex decoding for vector material.
(define (hex [text : String]) : byte_buf.ByteBuf
  (let
    [result : byte_buf.ByteBuf (byte_buf.new)]
    [source : (& text bytes) (byte_buf.str-as-bytes (& text))]
    [index : i64 0]
    (while (< index (byte_buf.bytes-length source))
      (let
        [high : i64 (cast (byte_buf.bytes-ref source index) : i64)]
        [low : i64 (cast (byte_buf.bytes-ref source (+ index 1)) : i64)]
        (set!
          high
          (if (<= high 57)
            (- high 48)
            (- high 87)))
        (set!
          low
          (if (<= low 57)
            (- low 48)
            (- low 87)))
        (set! result (byte_buf.push result (cast (+ (* high 16) low) : u8))))
      (set! index (+ index 2)))
    result))

;: Exact fixed owner from public hex.
(define (fixed [size : secret.SecretSize] [text : String]) : secret.SecretFixed
  (let
    [raw : byte_buf.ByteBuf (hex text)]
    (match (secret.fixed-from-bytes size (byte_buf.as-bytes (& raw)))
      [(SecretFixedOk owner) owner]
      [(SecretFixedErr _) (secret.fixed-zero size)])))

;: 1 when decrypting `cipher` under key/counter yields exactly `plain`.
(define (ctr-vector
  [key : String]
  [counter : String]
  [cipher : String]
  [plain : String]) : i64
  (let
    [input : byte_buf.ByteBuf (hex cipher)]
    [want : byte_buf.ByteBuf (hex plain)]
    (match (ctr.decrypt
      (fixed (secret.Secret32) key)
      (fixed (secret.Secret16) counter)
      (byte_buf.as-bytes (& input))
      4096
      ctr.never-cancelled)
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
                  [(SecretCompareOk true) 1]
                  [_ 0]))]
            [(SecretBytesErr _) 0]))]
      [(CtrErr _) 0])))

(define (main) : i64
  (let
    [score : i64 0]
    (set!
      score
      (+
        score
        (selector "example.com" false 22 "nnUK16ANsXd3hL31YfAkGOluSjU=" true)))
    (set!
      score
      (+
        score
        (selector "example.com" false 2222 "Wgcx+Fm+LmaWwC7rQ80eIf2uHe0=" true)))
    (set!
      score
      (+
        score
        (selector "2001:db8::1" true 22 "iZxN572sIIZjEzKLS6Xy7UOFRYQ=" true)))
    (set!
      score
      (+
        score
        (selector "2001:db8::1" true 2222 "oOCWz5sN4wEqApl8GLxdXMOxqpQ=" true)))
    (set!
      score
      (+
        score
        (selector "example.com" false 2222 "nnUK16ANsXd3hL31YfAkGOluSjU=" false)))
    (set!
      score
      (+
        score
        (ctr-vector
          "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4"
          "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"
          "601ec313775789a5b7a7f504bbf3d228f443e3ca4d62b59aca84e990cacaf5c52b0930daa23de94ce87017ba2d84988ddfc9c58db67aada613c2dd08457941a6"
          "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710")))
    (set!
      score
      (+
        score
        (ctr-vector
          "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4"
          "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"
          "60"
          "6b")))
    (set!
      score
      (+
        score
        (ctr-vector
          "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4"
          "ffffffffffffffffffffffffffffffff"
          "50fd97c3e61abb4873fb78df1e8e77e64b457cd68accda4a89fa236c06bf2605a1dd021ba826fb0a"
          "6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411")))
    (if (= score 8)
      42
      score)))