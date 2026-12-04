;; strict-v1 Ed25519: RFC 8032 vectors, scalar boundaries, point classes,
;; malformed lengths and the policy edge cases from "Taming the many EdDSAs";
;; then seed signing: RFC 8032 signatures, repeat determinism and OpenSSH
;; `seed || public` admission.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_secret as secret)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.test)

(define (hex-nibble [value : char]) : i64
  (cond
    [(and (>= value '0') (<= value '9')) (- (cast value : i64) 48)]
    [(and (>= value 'a') (<= value 'f')) (+ 10 (- (cast value : i64) 97))]
    [else -1]))

(define (hex-bytes [hex : String]) : buf.ByteBuf
  (let
    [length : i64 (string.string-length hex)]
    [out : buf.ByteBuf (buf.with-capacity (/ length 2))]
    [index : i64 0]
    (test.assert-i64-eq (% length 2) 0 "fixture hex length")
    (while (< index length)
      (let
        [high : i64 (hex-nibble (string.string-ref hex index))]
        [low : i64 (hex-nibble (string.string-ref hex (+ index 1)))]
        (test.assert-true (and (>= high 0) (>= low 0)) "fixture hex digits")
        (set! out (buf.push out (cast (+ (* 16 high) low) : u8)))
        (set! index (+ index 2))))
    out))

(define (hex-32 [hex : String]) : (Array u8 32)
  (let
    [bytes : buf.ByteBuf (hex-bytes hex)]
    [out : (Array u8 32) (make-array u8 32)]
    (test.assert-i64-eq
      (buf.bytes-length (buf.as-bytes (& bytes)))
      32
      "32-byte fixture")
    (for [i (iterator.range 0 32)]
      (set! (array-ref out i) (buf.bytes-ref (buf.as-bytes (& bytes)) i)))
    out))

(define (hex-64 [hex : String]) : (Array u8 64)
  (let
    [bytes : buf.ByteBuf (hex-bytes hex)]
    [out : (Array u8 64) (make-array u8 64)]
    (for [i (iterator.range 0 64)]
      (set! (array-ref out i) (buf.bytes-ref (buf.as-bytes (& bytes)) i)))
    out))

(define (same-32? [a : (Array u8 32)] [b : (Array u8 32)]) : bool
  (all? [i (iterator.range 0 32)]
    (= (array-ref a i) (array-ref b i))))

;; Key errors are 11..14 and signature rejections 21..25; 0 is valid.
(define (key-code [error : ed.Ed25519KeyError]) : i64
  (match error
    [(Ed25519KeyWrongLength) 11]
    [(Ed25519KeyNonCanonical) 12]
    [(Ed25519KeyIdentity) 13]
    [(Ed25519KeyNotPrimeOrder) 14]))

(define (rejection-code [rejection : ed.Ed25519Rejection]) : i64
  (match rejection
    [(Ed25519SignatureWrongLength) 21]
    [(Ed25519ScalarNotReduced) 22]
    [(Ed25519NonCanonicalR) 23]
    [(Ed25519RNotPrimeOrder) 24]
    [(Ed25519EquationMismatch) 25]))

(define (verify-bytes
  [key : (& bytes)]
  [message : (& bytes)]
  [signature : (& bytes)]) : i64
  (match (ed.public-key-parse key)
    [(Ed25519KeyErr error) (key-code error)]
    [(Ed25519KeyOk parsed)
      (test.assert-true
        (same-32? (ed.public-key-bytes (& parsed)) (hex-32-of key))
        "key bytes kept")
      (match (ed.verify parsed message signature)
        [(Ed25519Valid) 0]
        [(Ed25519Invalid rejection) (rejection-code rejection)]
        [(Ed25519HashFailure _) 99])]))

(define (hex-32-of [key : (& bytes)]) : (Array u8 32)
  (let
    [out : (Array u8 32) (make-array u8 32)]
    (for [i (iterator.range 0 32)]
      (set! (array-ref out i) (buf.bytes-ref key i)))
    out))

(define (verify-hex [key : String] [message : String] [signature : String]) : i64
  (let
    [k : buf.ByteBuf (hex-bytes key)]
    [m : buf.ByteBuf (hex-bytes message)]
    [s : buf.ByteBuf (hex-bytes signature)]
    (verify-bytes
      (buf.as-bytes (& k))
      (buf.as-bytes (& m))
      (buf.as-bytes (& s)))))

(define (key-hex [key : String]) : i64
  (let
    [k : buf.ByteBuf (hex-bytes key)]
    (match (ed.public-key-parse (buf.as-bytes (& k)))
      [(Ed25519KeyOk _) 0]
      [(Ed25519KeyErr error) (key-code error)])))

;; Flip bit `bit` of byte `index` in a hex fixture.
(define (flip-hex [hex : String] [index : i64] [bit : i64]) : buf.ByteBuf
  (let
    [bytes : buf.ByteBuf (hex-bytes hex)]
    [out : buf.ByteBuf
      (buf.with-capacity (buf.bytes-length (buf.as-bytes (& bytes))))]
    (for [i (iterator.range 0 (buf.bytes-length (buf.as-bytes (& bytes))))]
      (let
        [value : u8 (buf.bytes-ref (buf.as-bytes (& bytes)) i)]
        (set!
          out
          (buf.push
            out
            (if (= i index)
              (bit-xor value (cast (shl 1 bit) : u8))
              value)))))
    out))

(define (rfc1-key) : String
  "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")

(define (rfc1-sig) : String
  "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")

(define (rfc2-key) : String
  "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c")

(define (rfc2-sig) : String
  "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00")

;; RFC 8032 TEST 1024: a 1023-byte message spanning eight SHA-512 blocks.
(define (rfc1024-key) : String
  "278117fc144c72340f67d0f2316e8386ceffbf2b2428c9c51fef7c597f1d426e")

(define (rfc1024-message) : String
  "08b8b2b733424243760fe426a4b54908632110a66c2f6591eabd3345e3e4eb98fa6e264bf09efe12ee50f8f54e9f77b1e355f6c50544e23fb1433ddf73be84d879de7c0046dc4996d9e773f4bc9efe5738829adb26c81b37c93a1b270b20329d658675fc6ea534e0810a4432826bf58c941efb65d57a338bbd2e26640f89ffbc1a858efcb8550ee3a5e1998bd177e93a7363c344fe6b199ee5d02e82d522c4feba15452f80288a821a579116ec6dad2b3b310da903401aa62100ab5d1a36553e06203b33890cc9b832f79ef80560ccb9a39ce767967ed628c6ad573cb116dbefefd75499da96bd68a8a97b928a8bbc103b6621fcde2beca1231d206be6cd9ec7aff6f6c94fcd7204ed3455c68c83f4a41da4af2b74ef5c53f1d8ac70bdcb7ed185ce81bd84359d44254d95629e9855a94a7c1958d1f8ada5d0532ed8a5aa3fb2d17ba70eb6248e594e1a2297acbbb39d502f1a8c6eb6f1ce22b3de1a1f40cc24554119a831a9aad6079cad88425de6bde1a9187ebb6092cf67bf2b13fd65f27088d78b7e883c8759d2c4f5c65adb7553878ad575f9fad878e80a0c9ba63bcbcc2732e69485bbc9c90bfbd62481d9089beccf80cfe2df16a2cf65bd92dd597b0707e0917af48bbb75fed413d238f5555a7a569d80c3414a8d0859dc65a46128bab27af87a71314f318c782b23ebfe808b82b0ce26401d2e22f04d83d1255dc51addd3b75a2b1ae0784504df543af8969be3ea7082ff7fc9888c144da2af58429ec96031dbcad3dad9af0dcbaaaf268cb8fcffead94f3c7ca495e056a9b47acdb751fb73e666c6c655ade8297297d07ad1ba5e43f1bca32301651339e22904cc8c42f58c30c04aafdb038dda0847dd988dcda6f3bfd15c4b4c4525004aa06eeff8ca61783aacec57fb3d1f92b0fe2fd1a85f6724517b65e614ad6808d6f6ee34dff7310fdc82aebfd904b01e1dc54b2927094b2db68d6f903b68401adebf5a7e08d78ff4ef5d63653a65040cf9bfd4aca7984a74d37145986780fc0b16ac451649de6188a7dbdf191f64b5fc5e2ab47b57f7f7276cd419c17a3ca8e1b939ae49e488acba6b965610b5480109c8b17b80e1b7b750dfc7598d5d5011fd2dcc5600a32ef5b52a1ecc820e308aa342721aac0943bf6686b64b2579376504ccc493d97e6aed3fb0f9cd71a43dd497f01f17c0e2cb3797aa2a2f256656168e6c496afc5fb93246f6b1116398a346f1a641f3b041e989f7914f90cc2c7fff357876e506b50d334ba77c225bc307ba537152f3f1610e4eafe595f6d9d90d11faa933a15ef1369546868a7f3a45a96768d40fd9d03412c091c6315cf4fde7cb68606937380db2eaaa707b4c4185c32eddcdd306705e4dc1ffc872eeee475a64dfac86aba41c0618983f8741c5ef68d3a101e8a3b8cac60c905c15fc910840b94c00a0b9d0")

(define (rfc1024-sig) : String
  "0aab4c900501b3e24d7cdf4663326a3a87df5e4843b2cbdb67cbf6e460fec350aa5371b1508f9f4528ecea23c436d94b5e8fcd4f681e30a6ac00a9704a188a03")

;; RFC 8032 TEST 3 and TEST SHA(abc).
(define (rfc3-key) : String
  "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025")

(define (rfc3-sig) : String
  "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a")

(define (abc-key) : String
  "ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf")

(define (abc-message) : String
  "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")

(define (abc-sig) : String
  "dc2a4459e7369633a52b1bf277839a00201009a3efbf3ecb69bea2186c26b58909351fc9ac90b3ecfdfbc7c66431e0303dca179c138ac17ad9bef1177331a704")

(define (rfc8032-vectors) : unit
  (test.assert-i64-eq (verify-hex (rfc1-key) "" (rfc1-sig)) 0 "TEST 1")
  (test.assert-i64-eq (verify-hex (rfc2-key) "72" (rfc2-sig)) 0 "TEST 2")
  (test.assert-i64-eq (verify-hex (rfc3-key) "af82" (rfc3-sig)) 0 "TEST 3")
  (test.assert-i64-eq
    (verify-hex (abc-key) (abc-message) (abc-sig))
    0
    "TEST SHA(abc)")
  (test.assert-i64-eq
    (verify-hex (rfc1024-key) (rfc1024-message) (rfc1024-sig))
    0
    "TEST 1024"))

(define (mutations-and-lengths) : unit
  ; Wrong message, keys swapped, and single-bit flips in R, S and the key.
  (test.assert-i64-eq (verify-hex (rfc1-key) "00" (rfc1-sig)) 25 "message")
  (test.assert-i64-eq (verify-hex (rfc2-key) "" (rfc1-sig)) 25 "other key")
  (let
    [r-flip : buf.ByteBuf (flip-hex (rfc2-sig) 0 0)]
    [s-flip : buf.ByteBuf (flip-hex (rfc2-sig) 32 0)]
    [s-top : buf.ByteBuf (flip-hex (rfc2-sig) 63 7)]
    [k-flip : buf.ByteBuf (flip-hex (rfc2-key) 1 3)]
    [k : buf.ByteBuf (hex-bytes (rfc2-key))]
    [m : buf.ByteBuf (hex-bytes "72")]
    [s : buf.ByteBuf (hex-bytes (rfc2-sig))]
    (test.assert-true
      (>
        (verify-bytes
          (buf.as-bytes (& k))
          (buf.as-bytes (& m))
          (buf.as-bytes (& r-flip)))
        0)
      "R bit")
    (test.assert-i64-eq
      (verify-bytes
        (buf.as-bytes (& k))
        (buf.as-bytes (& m))
        (buf.as-bytes (& s-flip)))
      25
      "S bit")
    (test.assert-i64-eq
      (verify-bytes
        (buf.as-bytes (& k))
        (buf.as-bytes (& m))
        (buf.as-bytes (& s-top)))
      22
      "S high bit")
    (test.assert-true
      (>
        (verify-bytes
          (buf.as-bytes (& k-flip))
          (buf.as-bytes (& m))
          (buf.as-bytes (& s)))
        0)
      "key bit"))
  ; Signature lengths 0, 63 and 65; key lengths 0, 31 and 33.
  (test.assert-i64-eq (verify-hex (rfc1-key) "" "") 21 "empty signature")
  (test.assert-i64-eq
    (verify-hex
      (rfc1-key)
      ""
      "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a10")
    21
    "63 bytes")
  (test.assert-i64-eq
    (verify-hex
      (rfc1-key)
      ""
      "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b00")
    21
    "65 bytes")
  (test.assert-i64-eq (key-hex "") 11 "empty key")
  (test.assert-i64-eq
    (key-hex "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f70751")
    11
    "31-byte key")
  (test.assert-i64-eq
    (key-hex
      "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a00")
    11
    "33-byte key"))

(define (scalar-boundaries) : unit
  (let
    [order-minus-one : (Array u8 32)
      (hex-32
        "ecd3f55c1a631258d69cf7a2def9de1400000000000000000000000000000010")]
    [order : (Array u8 32) (ed.order-bytes)]
    [zero : (Array u8 32) (make-array u8 32)]
    [one : (Array u8 32) (ed.one-bytes)]
    [ones : (Array u8 32) (make-array u8 32)]
    [wide : (Array u8 64) (make-array u8 64)]
    (for [i (iterator.range 0 32)]
      (set! (array-ref ones i) (cast 255 : u8)))
    (test.assert-true (ed.scalar-canonical? zero) "0 < L")
    (test.assert-true (ed.scalar-canonical? order-minus-one) "L - 1 < L")
    (test.assert-false (ed.scalar-canonical? order) "L")
    (test.assert-false (ed.scalar-canonical? ones) "2^256 - 1")
    ; Wide reduction of L, of 0..63 and of 2^512 - 1.
    (for [i (iterator.range 0 32)]
      (set! (array-ref wide i) (array-ref order i)))
    (test.assert-true (same-32? (ed.scalar-reduce wide) zero) "L mod L")
    (for [i (iterator.range 0 64)]
      (set! (array-ref wide i) (cast i : u8)))
    (test.assert-true
      (same-32?
        (ed.scalar-reduce wide)
        (hex-32
          "7a3c6282f02d37a05023b60d5428e6cc5961d4c31221937adae0b574e4d07205"))
      "bytes 0..63")
    (for [i (iterator.range 0 64)]
      (set! (array-ref wide i) (cast 255 : u8)))
    (test.assert-true
      (same-32?
        (ed.scalar-reduce wide)
        (hex-32
          "000f9c44e31106a447938568a71b0ed065bef517d273ecce3d9a307c1b419903"))
      "2^512 - 1")
    ; Multiply-add at the input maxima and at L - 1.
    (test.assert-true
      (same-32?
        (ed.scalar-mul-add ones ones ones)
        (hex-32
          "d14df91389432c25ad60ff9791b9fd1d67bef517d273ecce3d9a307c1b419903"))
      "max * max + max")
    (test.assert-true
      (same-32?
        (ed.scalar-mul-add order-minus-one order-minus-one order-minus-one)
        zero)
      "(L-1)^2 + (L-1)")
    (test.assert-true
      (same-32? (ed.scalar-mul-add order-minus-one one one) zero)
      "(L-1) + 1")
    (test.assert-true
      (same-32? (ed.scalar-mul-add zero zero order-minus-one) order-minus-one)
      "0 * 0 + (L-1)")
    ; Pseudorandom triples from an arbitrary-precision model (seed 7384).
    (test.assert-true
      (same-32?
        (ed.scalar-mul-add
          (hex-32
            "bd3b5eeafa72cf88b4c1129112560af63e45a5f682a72b7c1e2fc3b84ba95dd2")
          (hex-32
            "e61e013ba6a6a10ad73a8e96018a7ea8162a83d1c919ee6bf5e1a485e2776db8")
          (hex-32
            "4f990715452998aebba0a80ed1179f64f15fabe2da30c879583d0d2410dc266f"))
        (hex-32
          "b9a04fd29b1fbe247723de70cba4edcec5ff58a594286407ad2266d2de4f5400"))
      "triple 1")
    (test.assert-true
      (same-32?
        (ed.scalar-mul-add
          (hex-32
            "4543f48115bdb8cbd70cf12195b395deba5b839cbfe82a2feed62516f6c7c0bb")
          (hex-32
            "5376de1c313ce294fc72eec7c5f5f3850dd9d2653c47e028cd4ace4703ced279")
          (hex-32
            "ff9dbf1dad85796ea25725027ff5fac9d0913df457cf4c39d8c027bf4923e26c"))
        (hex-32
          "e96c1b8ed803fadf083d3331ab37e2566ac5508ed130a9f0f5e16eef99a8f80b"))
      "triple 2")
    (test.assert-true
      (same-32?
        (ed.scalar-mul-add
          (hex-32
            "bf9e38f1e798e7b94973fe393f872120daaf11e276d024f8e14a55d057459545")
          (hex-32
            "270ea262e4c109405dbba7066f8c1f40c1c115223518286309f50fa40edbcfde")
          (hex-32
            "7a3e0e168c344cdddadc7f0a4fe615f347b97a677585489b6d026ede689b87b9"))
        (hex-32
          "f2c79e4685248a4035c01d5e20bb3b6b89691b8e8c8c046a538a588ef6b2400c"))
      "triple 3")))

;; A5 = [5]B. Each R = [r]B signature below is over the empty message with
;; k = SHA-512(R || A5) mod L and S = r + 5k mod L from an arbitrary-precision
;; model; docs/ed25519.md has the command.
(define (a5) : String
  "edc876d6831fd2105d0b4389ca2e283166469289146e2ce06faefe98b22548df")

;; Verify `r || s` under A5 over `message`.
(define (verify-a5 [message : String] [r : String] [s : String]) : i64
  (let
    [k : buf.ByteBuf (hex-bytes (a5))]
    [m : buf.ByteBuf (hex-bytes message)]
    [tail : buf.ByteBuf (hex-bytes s)]
    [signature : buf.ByteBuf
      (buf.append-bytes (hex-bytes r) (buf.as-bytes (& tail)))]
    (verify-bytes
      (buf.as-bytes (& k))
      (buf.as-bytes (& m))
      (buf.as-bytes (& signature)))))

(define (identity-hex) : String
  "0100000000000000000000000000000000000000000000000000000000000000")

(define (zero-hex) : String
  "0000000000000000000000000000000000000000000000000000000000000000")

(define (identity-s-hex) : String
  "5deef3e9c8708b8355a9f8287bae7022cd9ad846dff08dbe87a2441147fe9609")

(define (identity-s-plus-one-hex) : String
  "5eeef3e9c8708b8355a9f8287bae7022cd9ad846dff08dbe87a2441147fe9609")

(define (mixed-hex) : String
  "41484b65289d937d0b38db193f65bcf3aa3f81193d6cf9c75679b215a986e30a")

(define (equation-and-point-classes) : unit
  ; Canonical identity R verifies exactly when [S]B = [k]A.
  (test.assert-i64-eq
    (verify-a5 "" (identity-hex) (identity-s-hex))
    0
    "identity R, S = 5k")
  (test.assert-i64-eq
    (verify-a5 "" (identity-hex) (identity-s-plus-one-hex))
    25
    "identity R, S + 1")
  (test.assert-i64-eq
    (verify-a5 "00" (identity-hex) (identity-s-hex))
    25
    "identity R, other message")
  ; R = A5, B and 2B with S = r + 5k.
  (test.assert-i64-eq
    (verify-a5
      ""
      (a5)
      "a0b6b2f3e44a924052e51745d047275bd108909135aac5af58ae7106261b3104")
    0
    "R = A, S = 5 + 5k")
  (test.assert-i64-eq
    (verify-a5
      ""
      "5866666666666666666666666666666666666666666666666666666666666666"
      "00ceaf13f67c112be34ee78a6521ba5bd60ce702893d6a3520412aba885dbe0f")
    0
    "R = B, S = 1 + 5k")
  (test.assert-i64-eq
    (verify-a5
      ""
      "c9a3f86aae465f0e56513864510f3997561fa2c9e85ea21dc2292309f3cd6022"
      "6f09a86d6fa55fc80630b9bfa31aceb826f5b1fbcd2091e2ee1f94733e70650f")
    0
    "R = 2B, S = 2 + 5k")
  ; R classes: order 4 (y = 0), mixed order, negative zero, y = p, nonsquare.
  (test.assert-i64-eq
    (verify-a5 "" (zero-hex) (identity-s-hex))
    24
    "small-order R")
  (test.assert-i64-eq
    (verify-a5 "" (mixed-hex) (identity-s-hex))
    24
    "mixed-order R")
  (test.assert-i64-eq
    (verify-a5
      ""
      "0100000000000000000000000000000000000000000000000000000000000080"
      (identity-s-hex))
    23
    "negative-zero R")
  (test.assert-i64-eq
    (verify-a5
      ""
      "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"
      (identity-s-hex))
    23
    "y = p")
  (test.assert-i64-eq
    (verify-a5
      ""
      "0200000000000000000000000000000000000000000000000000000000000000"
      (identity-s-hex))
    23
    "nonsquare y = 2")
  ; Key classes.
  (test.assert-i64-eq (key-hex (a5)) 0 "A5")
  (test.assert-i64-eq (key-hex (identity-hex)) 13 "identity key")
  (test.assert-i64-eq (key-hex (zero-hex)) 14 "order-4 key")
  (test.assert-i64-eq (key-hex (mixed-hex)) 14 "mixed-order key")
  (test.assert-i64-eq
    (key-hex "0100000000000000000000000000000000000000000000000000000000000080")
    12
    "negative-zero key")
  (test.assert-i64-eq
    (key-hex "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f")
    12
    "y = p + 1")
  (test.assert-i64-eq
    (key-hex "0200000000000000000000000000000000000000000000000000000000000000")
    12
    "nonsquare key"))

;; Signer construction errors are 31..34 and signing errors 41..44.
(define (signer-code [error : ed.Ed25519SignerError]) : i64
  (match error
    [(Ed25519PrivateWrongLength _) 31]
    [(Ed25519SignerStorage _) 32]
    [(Ed25519SignerHash _) 33]
    [(Ed25519InvalidKeyPair) 34]))

(define (sign-code [error : ed.Ed25519SignError]) : i64
  (match error
    [(Ed25519SignerUnusable) 41]
    [(Ed25519SignStorage _) 42]
    [(Ed25519SignHash _) 43]
    [(Ed25519SignFault) 44]))

(define (same-64? [a : (Array u8 64)] [b : (Array u8 64)]) : bool
  (all? [i (iterator.range 0 64)]
    (= (array-ref a i) (array-ref b i))))

;: Check the signer's key, then sign `message` twice: both signatures must
;: equal `signature` byte for byte. Returns 0, or the first error code.
(define (check-signer
  [signer : (&mut ed.Ed25519Signer)]
  [key : String]
  [message : String]
  [signature : String]) : i64
  (let
    [m : buf.ByteBuf (hex-bytes message)]
    [want : (Array u8 64) (hex-64 signature)]
    [code : i64 0]
    (test.assert-true
      (same-32?
        (ed.public-key-bytes (& (ed.signer-public-key signer)))
        (hex-32 key))
      "derived public key")
    (for [_ (iterator.range 0 2)]
      (match (ed.sign signer (buf.as-bytes (& m)))
        [(Ed25519SignErr error) (set! code (sign-code error))]
        [(Ed25519Signed got)
          (test.assert-true (same-64? got want) "deterministic signature")]))
    code))

;: Sign with a signer built from the 32-byte `seed`.
(define (sign-hex
  [seed : String]
  [key : String]
  [message : String]
  [signature : String]) : i64
  (let
    [s : buf.ByteBuf (hex-bytes seed)]
    (match (secret.fixed-from-bytes (secret.Secret32) (buf.as-bytes (& s)))
      [(SecretFixedErr _) 32]
      [(SecretFixedOk owned)
        (match (ed.signer-from-seed owned)
          [(Ed25519SignerErr error) (signer-code error)]
          [(Ed25519SignerOk signer)
            (with
              ([live signer ed.close-signer])
              (check-signer (&mut live) key message signature))])])))

;: Admit OpenSSH's `seed || suffix` private value with inner and outer
;: public copies, then sign TEST 1's empty message.
(define (openssh-hex [private : String] [inner : String] [outer : String]) : i64
  (let
    [p : buf.ByteBuf (hex-bytes private)]
    [i : buf.ByteBuf (hex-bytes inner)]
    [o : buf.ByteBuf (hex-bytes outer)]
    [size
      (if (= (buf.bytes-length (buf.as-bytes (& p))) 64)
        (secret.Secret64)
        (secret.Secret32))]
    (match (secret.fixed-from-bytes size (buf.as-bytes (& p)))
      [(SecretFixedErr _) 32]
      [(SecretFixedOk owned)
        (match (ed.signer-from-openssh
          owned
          (buf.as-bytes (& i))
          (buf.as-bytes (& o)))
          [(Ed25519SignerErr error) (signer-code error)]
          [(Ed25519SignerOk signer)
            (with
              ([live signer ed.close-signer])
              (check-signer (&mut live) (rfc1-key) "" (rfc1-sig)))])])))

(define (rfc1-seed) : String
  "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")

;: TEST 1's key with the low bit of its first byte flipped when `flip` is set.
(define (maybe-flip [flip : bool]) : String
  (if flip
    (str_cat.str-cat "d6" (string.substring (rfc1-key) 2 62))
    (rfc1-key)))

(define (signing) : unit
  (test.assert-i64-eq
    (sign-hex (rfc1-seed) (rfc1-key) "" (rfc1-sig))
    0
    "sign TEST 1")
  (test.assert-i64-eq
    (sign-hex
      "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"
      (rfc2-key)
      "72"
      (rfc2-sig))
    0
    "sign TEST 2")
  (test.assert-i64-eq
    (sign-hex
      "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7"
      (rfc3-key)
      "af82"
      (rfc3-sig))
    0
    "sign TEST 3")
  (test.assert-i64-eq
    (sign-hex
      "f5e5767cf153319517630f226876b86c8160cc583bc013744c6bf255f5cc0ee5"
      (rfc1024-key)
      (rfc1024-message)
      (rfc1024-sig))
    0
    "sign TEST 1024")
  (test.assert-i64-eq
    (sign-hex
      "833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42"
      (abc-key)
      (abc-message)
      (abc-sig))
    0
    "sign TEST SHA(abc)")
  ; The same seed over another message gives another valid signature.
  (let
    [s : buf.ByteBuf (hex-bytes (rfc1-seed))]
    [m : buf.ByteBuf (hex-bytes "72")]
    [k : buf.ByteBuf (hex-bytes (rfc1-key))]
    (match (secret.fixed-from-bytes (secret.Secret32) (buf.as-bytes (& s)))
      [(SecretFixedErr _) (test.assert-true false "seed owner")]
      [(SecretFixedOk owned)
        (match (ed.signer-from-seed owned)
          [(Ed25519SignerErr _) (test.assert-true false "seed signer")]
          [(Ed25519SignerOk signer)
            (with
              ([live signer ed.close-signer])
              (match (ed.sign (&mut live) (buf.as-bytes (& m)))
                [(Ed25519SignErr _) (test.assert-true false "second message")]
                [(Ed25519Signed got)
                  (test.assert-false
                    (same-64? got (hex-64 (rfc1-sig)))
                    "message changes the signature")
                  (test.assert-i64-eq
                    (verify-bytes
                      (buf.as-bytes (& k))
                      (buf.as-bytes (& m))
                      (__tl_bytes-view got 0 64))
                    0
                    "second message verifies")]))])]))
  ; OpenSSH: every combination of a corrupted suffix, inner and outer copy
  ; is one invalid-key error; only all four agreeing admits the key.
  (for [mask (iterator.range 0 8)]
    (test.assert-i64-eq
      (openssh-hex
        (str_cat.str-cat (rfc1-seed) (maybe-flip (!= (bit-and mask 1) 0)))
        (maybe-flip (!= (bit-and mask 2) 0))
        (maybe-flip (!= (bit-and mask 4) 0)))
      (if (= mask 0)
        0
        34)
      "openssh copies"))
  ; Consistent copies of another valid key still disagree with the seed.
  (test.assert-i64-eq
    (openssh-hex (str_cat.str-cat (rfc1-seed) (rfc2-key)) (rfc2-key) (rfc2-key))
    34
    "openssh foreign key")
  (test.assert-i64-eq
    (openssh-hex (rfc1-seed) (rfc1-key) (rfc1-key))
    31
    "openssh private length")
  (test.assert-i64-eq
    (openssh-hex
      (str_cat.str-cat (rfc1-seed) (rfc1-key))
      (string.substring (rfc1-key) 0 62)
      (rfc1-key))
    34
    "openssh inner length")
  ; A fixed owner of the wrong size is refused before any secret read.
  (let
    [s : buf.ByteBuf (hex-bytes (str_cat.str-cat (rfc1-seed) (rfc1-key)))]
    (match (secret.fixed-from-bytes (secret.Secret64) (buf.as-bytes (& s)))
      [(SecretFixedErr _) (test.assert-true false "64-byte owner")]
      [(SecretFixedOk owned)
        (match (ed.signer-from-seed owned)
          [(Ed25519SignerErr error)
            (test.assert-i64-eq (signer-code error) 31 "seed length")]
          [(Ed25519SignerOk signer)
            (ed.close-signer signer)
            (test.assert-true false "64-byte seed admitted")])])))

(define (main) : i64
  (rfc8032-vectors)
  (mutations-and-lengths)
  (scalar-boundaries)
  (equation-and-point-classes)
  (signing)
  42)