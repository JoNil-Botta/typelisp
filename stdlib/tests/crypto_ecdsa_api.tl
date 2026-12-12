;; Exact-message ECDSA verification, strict DER and fixed-width boundaries.
(import stdlib.byte_buf as buf)
(import stdlib.crypto_ecdsa as ecdsa)
(import stdlib.crypto_sha256 as sha)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)
(cfg compile-profile (import stdlib.profile))

(define (rfc-key) : String
  "0460fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb67903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299")

(define (rfc-r) : String
  "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716")

(define (rfc-s) : String
  "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8")

(define (rfc-der) : String
  "3046022100efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716022100f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8")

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

(define (parse-key [curve : ecdsa.NamedCurve] [hex : String]) : ecdsa.PublicKey
  (let
    [encoded : buf.ByteBuf (hex-bytes hex)]
    (match (ecdsa.public-key-parse curve (buf.as-bytes (& encoded)))
      [(PublicKeyOk key) key]
      [(PublicKeyErr _) (io.panic "fixture public point")])))

(define (public-key [hex : String]) : ecdsa.PublicKey
  (parse-key (ecdsa.Secp256r1) hex))

(define (verify-sha256
  [key : (& ecdsa.PublicKey)]
  [message : (& bytes)]
  [signature : (& bytes)]) : ecdsa.EcdsaVerifyResult
  (ecdsa.verify key (ecdsa.EcdsaSha256) message signature))

(define (expect-result [result : ecdsa.EcdsaVerifyResult] [valid : bool]) : unit
  (match result
    [(EcdsaValid) (test.assert-true valid "unexpected valid signature")]
    [(EcdsaInvalidSignature)
      (test.assert-true (not valid) "signature rejected")]
    [(EcdsaHashFailure) (test.assert-true false "unexpected hash failure")]))

(define (append-integer [out : buf.ByteBuf] [raw : (& raw bytes)]) : buf.ByteBuf
  (let
    [start : i64 0]
    [length : i64 (buf.bytes-length raw)]
    (while (and
      (< start (- length 1))
      (= (buf.bytes-ref raw start) (cast 0 : u8)))
      (set! start (+ start 1)))
    (let
      [padding : bool (>= (buf.bytes-ref raw start) (cast 128 : u8))]
      [result : buf.ByteBuf
        (buf.push
          (buf.push out (cast 2 : u8))
          (cast
            (+
              (- length start)
              (if padding
                1
                0))
            : u8))]
      (if padding
        (set! result (buf.push result (cast 0 : u8)))
        unit)
      (buf.append-bytes-range result raw start (- length start)))))

(define (canonical-signature [r : String] [s : String]) : buf.ByteBuf
  (let
    [r-bytes : buf.ByteBuf (hex-bytes r)]
    [s-bytes : buf.ByteBuf (hex-bytes s)]
    [out : buf.ByteBuf
      (buf.push
        (buf.push (buf.with-capacity 72) (cast 0x30 : u8))
        (cast 0 : u8))]
    (set! out (append-integer out (buf.as-bytes (& r-bytes))))
    (set! out (append-integer out (buf.as-bytes (& s-bytes))))
    (let
      [length : i64 (buf.length (& out))]
      (buf.set! out 1 (cast (- length 2) : u8)))))

(define (expect-same-bytes [left : (& left bytes)] [right : (& right bytes)]) : unit
  (test.assert-i64-eq
    (buf.bytes-length left)
    (buf.bytes-length right)
    "DER fixture width")
  (let
    [index : i64 0]
    (while (< index (buf.bytes-length left))
      (test.assert-i64-eq
        (cast (buf.bytes-ref left index) : i64)
        (cast (buf.bytes-ref right index) : i64)
        "DER fixture byte")
      (set! index (+ index 1)))))

(define (message-vector
  [key-hex : String]
  [message : (& message bytes)]
  [signature : (& signature bytes)]
  [valid : bool]) : unit
  (let
    [key : ecdsa.PublicKey (public-key key-hex)]
    (cfg
      compile-profile
      (let
        [before : i64 (profile.alloc-total)]
        [live : i64 (profile.alloc-live)]
        (profile.alloc-reset-peak)
        (expect-result (verify-sha256 (& key) message signature) valid)
        (test.assert-i64-eq
          (profile.alloc-total)
          before
          "verification allocates nothing")
        (test.assert-i64-eq
          (profile.alloc-peak)
          live
          "verification arena peak unchanged"))
      (expect-result (verify-sha256 (& key) message signature) valid))))

;: A NIST SigVer row: retain the original raw values and compare their DER
;: conversion to a separately checked-in canonical encoding before verifying.
(define (nist-vector
  [message-hex : String]
  [key-hex : String]
  [r : String]
  [s : String]
  [der-hex : String]
  [valid : bool]) : unit
  (let
    [message : buf.ByteBuf (hex-bytes message-hex)]
    [key : buf.ByteBuf (hex-bytes (string.copy (& key-hex)))]
    [der : buf.ByteBuf (hex-bytes der-hex)]
    [converted : buf.ByteBuf (canonical-signature r s)]
    (expect-same-bytes (buf.as-bytes (& der)) (buf.as-bytes (& converted)))
    (match (ecdsa.public-key-parse (ecdsa.Secp256r1) (buf.as-bytes (& key)))
      [(PublicKeyErr _) (test.assert-true (not valid) "NIST key validation")]
      [(PublicKeyOk _)
        (message-vector
          key-hex
          (buf.as-bytes (& message))
          (buf.as-bytes (& der))
          valid)])))

;: RFC 6979 A.2.5: SHA-256("sample"), including the valid paired n-s.
(define (rfc-vectors) : unit
  (let
    [der : buf.ByteBuf (hex-bytes (rfc-der))]
    [converted : buf.ByteBuf (canonical-signature (rfc-r) (rfc-s))]
    [terminated (buf.push (buf.from-string "sample") (cast 0 : u8))]
    [paired : buf.ByteBuf
      (canonical-signature
        (rfc-r)
        "0834e36ad29a83bf2bc9385e491d6099c8fdf9d1ed67aa7ea5f51f93782857a9")]
    (expect-same-bytes (buf.as-bytes (& der)) (buf.as-bytes (& converted)))
    (test.assert-i64-eq (buf.length (& der)) 72 "two sign pads")
    (test.assert-i64-eq (buf.length (& paired)) 71 "one sign pad")
    (message-vector
      (rfc-key)
      (buf.str-as-bytes "sample")
      (buf.as-bytes (& der))
      true)
    (message-vector
      (rfc-key)
      (buf.str-as-bytes "sample")
      (buf.as-bytes (& paired))
      true)
    (message-vector
      (rfc-key)
      (buf.str-as-bytes "samplf")
      (buf.as-bytes (& der))
      false)
    (message-vector
      (rfc-key)
      (buf.str-as-bytes "sample0")
      (buf.as-bytes (& der))
      false)
    (message-vector
      (rfc-key)
      (buf.as-bytes (& terminated))
      (buf.as-bytes (& der))
      false)
    (message-vector
      (rfc-key)
      (buf.str-as-bytes "")
      (buf.as-bytes (& der))
      false)
    (let
      [swapped : buf.ByteBuf (canonical-signature (rfc-s) (rfc-r))]
      [duplicate-r : buf.ByteBuf (canonical-signature (rfc-r) (rfc-r))]
      [duplicate-s : buf.ByteBuf (canonical-signature (rfc-s) (rfc-s))]
      [key : ecdsa.PublicKey (public-key (rfc-key))]
      [index : i64 0]
      (expect-result
        (verify-sha256
          (& key)
          (buf.str-as-bytes "sample")
          (buf.as-bytes (& swapped)))
        false)
      (expect-result
        (verify-sha256
          (& key)
          (buf.str-as-bytes "sample")
          (buf.as-bytes (& duplicate-r)))
        false)
      (expect-result
        (verify-sha256
          (& key)
          (buf.str-as-bytes "sample")
          (buf.as-bytes (& duplicate-s)))
        false)
      (while (< index 72)
        (let
          [changed : buf.ByteBuf (buf.from-bytes (buf.as-bytes (& der)))]
          (set!
            changed
            (buf.set!
              changed
              index
              (bit-xor (buf.ref (& der) index) (cast 1 : u8))))
          (expect-result
            (verify-sha256
              (& key)
              (buf.str-as-bytes "sample")
              (buf.as-bytes (& changed)))
            false))
        (set! index (+ index 1))))
    (match (sha.digest (buf.str-as-bytes "sample"))
      [(Sha256FinalizeErr _) (test.assert-true false "sample digest")]
      [(Sha256FinalizeOk digest)
        (let
          [octets : (Array u8 32) (sha.digest-bytes (& digest))]
          (message-vector
            (rfc-key)
            (__tl_bytes-view octets 0 32)
            (buf.as-bytes (& der))
            false))])
    ;; A different valid key, rather than a malformed SEC1 encoding.
    (message-vector
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
      (buf.str-as-bytes "sample")
      (buf.as-bytes (& der))
      false)))

(define (expect-invalid-der [hex : String]) : unit
  (let
    [signature : buf.ByteBuf (hex-bytes hex)]
    (message-vector
      (rfc-key)
      (buf.str-as-bytes "sample")
      (buf.as-bytes (& signature))
      false)))

;: Every possible tag and length octet, and every prefix of a valid signature.
(define (der-mutations) : unit
  (let
    [der : buf.ByteBuf (hex-bytes (rfc-der))]
    [key : ecdsa.PublicKey (public-key (rfc-key))]
    [positions : (Array i64 6) (array 0 1 2 3 37 38)]
    [slot : i64 0]
    [length : i64 0]
    (while (< length 72)
      (expect-result
        (verify-sha256
          (& key)
          (buf.str-as-bytes "sample")
          (buf.bytes-slice-view (buf.as-bytes (& der)) 0 length))
        false)
      ;; Keep the outer frame valid too, so truncated INTEGER headers and
      ;; contents reach their own bounds checks instead of the SEQUENCE check.
      (if (>= length 8)
        (let
          [truncated : buf.ByteBuf
            (buf.from-bytes-range (buf.as-bytes (& der)) 0 length)]
          (set! truncated (buf.set! truncated 1 (cast (- length 2) : u8)))
          (expect-result
            (verify-sha256
              (& key)
              (buf.str-as-bytes "sample")
              (buf.as-bytes (& truncated)))
            false))
        unit)
      (set! length (+ length 1)))
    (while (< slot 6)
      (let
        [at : i64 (array-ref positions slot)]
        [value : i64 0]
        (while (< value 256)
          (if (!= value (cast (buf.ref (& der) at) : i64))
            (let
              [changed : buf.ByteBuf (buf.from-bytes (buf.as-bytes (& der)))]
              (set! changed (buf.set! changed at (cast value : u8)))
              (expect-result
                (verify-sha256
                  (& key)
                  (buf.str-as-bytes "sample")
                  (buf.as-bytes (& changed)))
                false))
            unit)
          (set! value (+ value 1))))
      (set! slot (+ slot 1)))
    (let
      [value : i64 0]
      (while (< value 256)
        (let
          [appended : buf.ByteBuf
            (buf.push (buf.from-bytes (buf.as-bytes (& der))) (cast value : u8))]
          (expect-result
            (verify-sha256
              (& key)
              (buf.str-as-bytes "sample")
              (buf.as-bytes (& appended)))
            false))
        (set! value (+ value 1)))))
  (expect-invalid-der "30060200020101")
  (expect-invalid-der "30060201010200")
  (expect-invalid-der "3006020100020101")
  (expect-invalid-der "3006020101020100")
  (expect-invalid-der "3006020180020101")
  (expect-invalid-der "30060201010201ff")
  (expect-invalid-der "300702020001020101")
  (expect-invalid-der "30070201010202007f")
  (expect-invalid-der "3080060201010201010000")
  (expect-invalid-der "308106020101020101")
  (expect-invalid-der "30820006020101020101")
  (expect-invalid-der "300702810101020101")
  (expect-invalid-der "300702010102810101")
  (expect-invalid-der "300602010102010100")
  (expect-invalid-der "3009020101020101020101")
  (expect-invalid-der "3003020101")
  (expect-invalid-der "3006020101030101"))

;: Every unsigned width, both sign-bit classes, and minimal padding. The
;: parser itself distinguishes canonical values from mathematical validity.
(define (integer-boundaries [limit : i64]) : unit
  (let
    [width : i64 1]
    (while (<= width limit)
      (let
        [high : i64 0]
        (while (< high 2)
          (let
            [raw : buf.ByteBuf (buf.with-capacity width)]
            [count : i64 1]
            [out : buf.ByteBuf (buf.with-capacity (+ limit 3))]
            (set!
              raw
              (buf.push
                raw
                (cast
                  (if (= high 0)
                    1
                    128)
                  : u8)))
            (while (< count width)
              (set! raw (buf.push raw (cast 0 : u8)))
              (set! count (+ count 1)))
            (set! out (append-integer out (buf.as-bytes (& raw))))
            (match (ecdsa.ecdsa-der-integer (buf.as-bytes (& out)) 0 limit)
              [(EcdsaOctetsInvalid)
                (test.assert-true false "canonical integer")]
              [(EcdsaOctetsOk value)
                (test.assert-i64-eq
                  value.next
                  (+ (+ width 2) high)
                  "integer cursor")
                (test.assert-i64-eq
                  (cast (array-ref value.octets (- limit width)) : i64)
                  (if (= high 0)
                    1
                    128)
                  "unsigned network order")])
            ;; Deleting a required pad or adding an unnecessary pad is invalid.
            (if (= high 1)
              (let
                [negative : buf.ByteBuf
                  (buf.append-bytes
                    (buf.push
                      (buf.push (buf.with-capacity (+ limit 3)) (cast 2 : u8))
                      (cast width : u8))
                    (buf.as-bytes (& raw)))]
                (match (ecdsa.ecdsa-der-integer
                  (buf.as-bytes (& negative))
                  0
                  limit)
                  [(EcdsaOctetsInvalid) unit]
                  [(EcdsaOctetsOk _)
                    (test.assert-true false "missing sign pad")]))
              (let
                [padded : buf.ByteBuf
                  (buf.append-bytes
                    (buf.push
                      (buf.push
                        (buf.push (buf.with-capacity (+ limit 3)) (cast 2 : u8))
                        (cast (+ width 1) : u8))
                      (cast 0 : u8))
                    (buf.as-bytes (& raw)))]
                (match (ecdsa.ecdsa-der-integer
                  (buf.as-bytes (& padded))
                  0
                  limit)
                  [(EcdsaOctetsInvalid) unit]
                  [(EcdsaOctetsOk _) (test.assert-true false "extra sign pad")]))))
          (set! high (+ high 1))))
      (set! width (+ width 1)))))

(define (range-boundary [value : String]) : unit
  (let
    [r : buf.ByteBuf (canonical-signature (string.copy (& value)) "01")]
    [s : buf.ByteBuf (canonical-signature "01" value)]
    (message-vector
      (rfc-key)
      (buf.str-as-bytes "sample")
      (buf.as-bytes (& r))
      false)
    (message-vector
      (rfc-key)
      (buf.str-as-bytes "sample")
      (buf.as-bytes (& s))
      false)))

;: Public-only constructed regression: with message "sample", let e=SHA256(M),
;: R.x=n+3 and s=1, so Q=3^-1(R-eG). This valid 8-byte r=3,s=1 signature
;: requires x mod n. No private key/nonce is present or generated by the tests.
(define (verification-edges) : unit
  (let
    [shortest : buf.ByteBuf (hex-bytes "3006020103020101")]
    [identity : buf.ByteBuf (hex-bytes "3006020101020101")]
    (message-vector
      "049541305a3dc7398100ef47177f647ff3fa559f104b1aa065b3b00ee6a64cc9987a76aefda0e08e921651cbb8e11819b4ee784aea57b9487ad54af93ae780e68d"
      (buf.str-as-bytes "sample")
      (buf.as-bytes (& shortest))
      true)
    (let
      [paired : buf.ByteBuf
        (canonical-signature
          "03"
          "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550")]
      (message-vector
        "049541305a3dc7398100ef47177f647ff3fa559f104b1aa065b3b00ee6a64cc9987a76aefda0e08e921651cbb8e11819b4ee784aea57b9487ad54af93ae780e68d"
        (buf.str-as-bytes "sample")
        (buf.as-bytes (& paired))
        true))
    ;; Q=-eG with r=s=1 gives [e]G+Q=infinity and must be rejected.
    (message-vector
      "048fd61a7eabb661c7ad2fb0bc145ae8dc62324d06ff769cf9062a354d6703ba1ea90a588dc45643d11ebdf344f2d26a5e1fd6ba941cc46ce35ac8eea1e2678dd7"
      (buf.str-as-bytes "sample")
      (buf.as-bytes (& identity))
      false))
  (range-boundary "00")
  (range-boundary
    "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
  (range-boundary
    "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632552")
  (range-boundary
    "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")
  (expect-invalid-der
    "3027022200010000000000000000000000000000000000000000000000000000000000000000020101")
  (expect-invalid-der
    "3027022201000000000000000000000000000000000000000000000000000000000000000000020101"))

(define (key-rejection [hex : String]) : unit
  (let
    [encoded : buf.ByteBuf (hex-bytes hex)]
    (match (ecdsa.public-key-parse (ecdsa.Secp256r1) (buf.as-bytes (& encoded)))
      [(PublicKeyErr _) unit]
      [(PublicKeyOk _) (test.assert-true false "invalid SEC1 key accepted")])))

(define (key-boundaries) : unit
  (key-rejection "00")
  (key-rejection
    "036b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296")
  (key-rejection
    "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f4")
  (key-rejection
    "04ffffffff00000001000000000000000000000000ffffffffffffffffffffffff4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5")
  ;; secp256k1 generator is not on secp256r1.
  (key-rejection
    "0479be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8"))

;; NIST CAVP FIPS 186-4 ECDSA SigVer.rsp, complete [P-256,SHA-256]
;; section (15 cases: 3 pass, 12 fail), downloaded from
;; https://csrc.nist.gov/CSRC/media/Projects/Cryptographic-Algorithm-Validation-Program/documents/dss/186-4ecdsatestvectors.zip
;; Archive SHA256 fe47cc92b4cee418236125c9ffbcd9bb01c8c34e74a4ba195d954bcb72824752.
;; Original r/s are retained beside canonical DER. No runtime file/provider I/O.
(define (nist-vectors) : unit
  ;; NIST row 1: F (3 - S changed)
  (nist-vector
    "e4796db5f785f207aa30d311693b3702821dff1168fd2e04c0836825aefd850d9aa60326d88cde1a23c7745351392ca2288d632c264f197d05cd424a30336c19fd09bb229654f0222fcb881a4b35c290a093ac159ce13409111ff0358411133c24f5b8e2090d6db6558afc36f06ca1f6ef779785adba68db27a409859fc4c4a0"
    "0487f8f2b218f49845f6f10eec3877136269f5c1a54736dbdf69f89940cad41555e15f369036f49842fac7a86c8a2b0557609776814448b8f5e84aa9f4395205e9"
    "d19ff48b324915576416097d2544f7cbdf8768b1454ad20e0baac50e211f23b0"
    "a3e81e59311cdfff2d4784949f7a2cb50ba6c3a91fa54710568e61aca3e847c6"
    "3046022100d19ff48b324915576416097d2544f7cbdf8768b1454ad20e0baac50e211f23b0022100a3e81e59311cdfff2d4784949f7a2cb50ba6c3a91fa54710568e61aca3e847c6"
    false)
  ;; NIST row 2: F (2 - R changed)
  (nist-vector
    "069a6e6b93dfee6df6ef6997cd80dd2182c36653cef10c655d524585655462d683877f95ecc6d6c81623d8fac4e900ed0019964094e7de91f1481989ae1873004565789cbf5dc56c62aedc63f62f3b894c9c6f7788c8ecaadc9bd0e81ad91b2b3569ea12260e93924fdddd3972af5273198f5efda0746219475017557616170e"
    "045cf02a00d205bdfee2016f7421807fc38ae69e6b7ccd064ee689fc1a94a9f7d2ec530ce3cc5c9d1af463f264d685afe2b4db4b5828d7e61b748930f3ce622a85"
    "dc23d130c6117fb5751201455e99f36f59aba1a6a21cf2d0e7481a97451d6693"
    "d6ce7708c18dbf35d4f8aa7240922dc6823f2e7058cbc1484fcad1599db5018c"
    "3046022100dc23d130c6117fb5751201455e99f36f59aba1a6a21cf2d0e7481a97451d6693022100d6ce7708c18dbf35d4f8aa7240922dc6823f2e7058cbc1484fcad1599db5018c"
    false)
  ;; NIST row 3: F (4 - Q changed)
  (nist-vector
    "df04a346cf4d0e331a6db78cca2d456d31b0a000aa51441defdb97bbeb20b94d8d746429a393ba88840d661615e07def615a342abedfa4ce912e562af714959896858af817317a840dcff85a057bb91a3c2bf90105500362754a6dd321cdd86128cfc5f04667b57aa78c112411e42da304f1012d48cd6a7052d7de44ebcc01de"
    "042ddfd145767883ffbb0ac003ab4a44346d08fa2570b3120dcce94562422244cb5f70c7d11ac2b7a435ccfbbae02c3df1ea6b532cc0e9db74f93fffca7c6f9a64"
    "9913111cff6f20c5bf453a99cd2c2019a4e749a49724a08774d14e4c113edda8"
    "9467cd4cd21ecb56b0cab0a9a453b43386845459127a952421f5c6382866c5cc"
    "30460221009913111cff6f20c5bf453a99cd2c2019a4e749a49724a08774d14e4c113edda80221009467cd4cd21ecb56b0cab0a9a453b43386845459127a952421f5c6382866c5cc"
    false)
  ;; NIST row 4: P (0 )
  (nist-vector
    "e1130af6a38ccb412a9c8d13e15dbfc9e69a16385af3c3f1e5da954fd5e7c45fd75e2b8c36699228e92840c0562fbf3772f07e17f1add56588dd45f7450e1217ad239922dd9c32695dc71ff2424ca0dec1321aa47064a044b7fe3c2b97d03ce470a592304c5ef21eed9f93da56bb232d1eeb0035f9bf0dfafdcc4606272b20a3"
    "04e424dc61d4bb3cb7ef4344a7f8957a0c5134e16f7a67c074f82e6e12f49abf3c970eed7aa2bc48651545949de1dddaf0127e5965ac85d1243d6f60e7dfaee927"
    "bf96b99aa49c705c910be33142017c642ff540c76349b9dab72f981fd9347f4f"
    "17c55095819089c2e03b9cd415abdf12444e323075d98f31920b9e0f57ec871c"
    "3045022100bf96b99aa49c705c910be33142017c642ff540c76349b9dab72f981fd9347f4f022017c55095819089c2e03b9cd415abdf12444e323075d98f31920b9e0f57ec871c"
    true)
  ;; Same valid signature with s replaced by n-s.
  (nist-vector
    "e1130af6a38ccb412a9c8d13e15dbfc9e69a16385af3c3f1e5da954fd5e7c45fd75e2b8c36699228e92840c0562fbf3772f07e17f1add56588dd45f7450e1217ad239922dd9c32695dc71ff2424ca0dec1321aa47064a044b7fe3c2b97d03ce470a592304c5ef21eed9f93da56bb232d1eeb0035f9bf0dfafdcc4606272b20a3"
    "04e424dc61d4bb3cb7ef4344a7f8957a0c5134e16f7a67c074f82e6e12f49abf3c970eed7aa2bc48651545949de1dddaf0127e5965ac85d1243d6f60e7dfaee927"
    "bf96b99aa49c705c910be33142017c642ff540c76349b9dab72f981fd9347f4f"
    "e83aaf697e6f763e1fc4632bea5420ed7898c87d313e0f5361ae2cb3a4769e35"
    "3046022100bf96b99aa49c705c910be33142017c642ff540c76349b9dab72f981fd9347f4f022100e83aaf697e6f763e1fc4632bea5420ed7898c87d313e0f5361ae2cb3a4769e35"
    true)
  ;; NIST row 5: P (0 )
  (nist-vector
    "73c5f6a67456ae48209b5f85d1e7de7758bf235300c6ae2bdceb1dcb27a7730fb68c950b7fcada0ecc4661d3578230f225a875e69aaa17f1e71c6be5c831f22663bac63d0c7a9635edb0043ff8c6f26470f02a7bc56556f1437f06dfa27b487a6c4290d8bad38d4879b334e341ba092dde4e4ae694a9c09302e2dbf443581c08"
    "04e0fc6a6f50e1c57475673ee54e3a57f9a49f3328e743bf52f335e3eeaa3d28647f59d689c91e463607d9194d99faf316e25432870816dde63f5d4b373f12f22a"
    "1d75830cd36f4c9aa181b2c4221e87f176b7f05b7c87824e82e396c88315c407"
    "cb2acb01dac96efc53a32d4a0d85d0c2e48955214783ecf50a4f0414a319c05a"
    "304502201d75830cd36f4c9aa181b2c4221e87f176b7f05b7c87824e82e396c88315c407022100cb2acb01dac96efc53a32d4a0d85d0c2e48955214783ecf50a4f0414a319c05a"
    true)
  ;; Same valid signature with s replaced by n-s.
  (nist-vector
    "73c5f6a67456ae48209b5f85d1e7de7758bf235300c6ae2bdceb1dcb27a7730fb68c950b7fcada0ecc4661d3578230f225a875e69aaa17f1e71c6be5c831f22663bac63d0c7a9635edb0043ff8c6f26470f02a7bc56556f1437f06dfa27b487a6c4290d8bad38d4879b334e341ba092dde4e4ae694a9c09302e2dbf443581c08"
    "04e0fc6a6f50e1c57475673ee54e3a57f9a49f3328e743bf52f335e3eeaa3d28647f59d689c91e463607d9194d99faf316e25432870816dde63f5d4b373f12f22a"
    "1d75830cd36f4c9aa181b2c4221e87f176b7f05b7c87824e82e396c88315c407"
    "34d534fd25369104ac5cd2b5f27a2f3cd85da58c5f93b18fe96ac6ae594964f7"
    "304402201d75830cd36f4c9aa181b2c4221e87f176b7f05b7c87824e82e396c88315c407022034d534fd25369104ac5cd2b5f27a2f3cd85da58c5f93b18fe96ac6ae594964f7"
    true)
  ;; NIST row 6: F (2 - R changed)
  (nist-vector
    "666036d9b4a2426ed6585a4e0fd931a8761451d29ab04bd7dc6d0c5b9e38e6c2b263ff6cb837bd04399de3d757c6c7005f6d7a987063cf6d7e8cb38a4bf0d74a282572bd01d0f41e3fd066e3021575f0fa04f27b700d5b7ddddf50965993c3f9c7118ed78888da7cb221849b3260592b8e632d7c51e935a0ceae15207bedd548"
    "04a849bef575cac3c6920fbce675c3b787136209f855de19ffe2e8d29b31a5ad86bf5fe4f7858f9b805bd8dcc05ad5e7fb889de2f822f3d8b41694e6c55c16b471"
    "25acc3aa9d9e84c7abf08f73fa4195acc506491d6fc37cb9074528a7db87b9d6"
    "9b21d5b5259ed3f2ef07dfec6cc90d3a37855d1ce122a85ba6a333f307d31537"
    "3045022025acc3aa9d9e84c7abf08f73fa4195acc506491d6fc37cb9074528a7db87b9d60221009b21d5b5259ed3f2ef07dfec6cc90d3a37855d1ce122a85ba6a333f307d31537"
    false)
  ;; NIST row 7: F (4 - Q changed)
  (nist-vector
    "7e80436bce57339ce8da1b5660149a20240b146d108deef3ec5da4ae256f8f894edcbbc57b34ce37089c0daa17f0c46cd82b5a1599314fd79d2fd2f446bd5a25b8e32fcf05b76d644573a6df4ad1dfea707b479d97237a346f1ec632ea5660efb57e8717a8628d7f82af50a4e84b11f21bdff6839196a880ae20b2a0918d58cd"
    "043dfb6f40f2471b29b77fdccba72d37c21bba019efa40c1c8f91ec405d7dcc5dff22f953f1e395a52ead7f3ae3fc47451b438117b1e04d613bc8555b7d6e6d1bb"
    "548886278e5ec26bed811dbb72db1e154b6f17be70deb1b210107decb1ec2a5a"
    "e93bfebd2f14f3d827ca32b464be6e69187f5edbd52def4f96599c37d58eee75"
    "30450220548886278e5ec26bed811dbb72db1e154b6f17be70deb1b210107decb1ec2a5a022100e93bfebd2f14f3d827ca32b464be6e69187f5edbd52def4f96599c37d58eee75"
    false)
  ;; NIST row 8: F (1 - Message changed)
  (nist-vector
    "1669bfb657fdc62c3ddd63269787fc1c969f1850fb04c933dda063ef74a56ce13e3a649700820f0061efabf849a85d474326c8a541d99830eea8131eaea584f22d88c353965dabcdc4bf6b55949fd529507dfb803ab6b480cd73ca0ba00ca19c438849e2cea262a1c57d8f81cd257fb58e19dec7904da97d8386e87b84948169"
    "0469b7667056e1e11d6caf6e45643f8b21e7a4bebda463c7fdbc13bc98efbd0214d3f9b12eb46c7c6fda0da3fc85bc1fd831557f9abc902a3be3cb3e8be7d1aa2f"
    "288f7a1cd391842cce21f00e6f15471c04dc182fe4b14d92dc18910879799790"
    "247b3c4e89a3bcadfea73c7bfd361def43715fa382b8c3edf4ae15d6e55e9979"
    "30440220288f7a1cd391842cce21f00e6f15471c04dc182fe4b14d92dc189108797997900220247b3c4e89a3bcadfea73c7bfd361def43715fa382b8c3edf4ae15d6e55e9979"
    false)
  ;; NIST row 9: F (3 - S changed)
  (nist-vector
    "3fe60dd9ad6caccf5a6f583b3ae65953563446c4510b70da115ffaa0ba04c076115c7043ab8733403cd69c7d14c212c655c07b43a7c71b9a4cffe22c2684788ec6870dc2013f269172c822256f9e7cc674791bf2d8486c0f5684283e1649576efc982ede17c7b74b214754d70402fb4bb45ad086cf2cf76b3d63f7fce39ac970"
    "04bf02cbcf6d8cc26e91766d8af0b164fc5968535e84c158eb3bc4e2d79c3cc682069ba6cb06b49d60812066afa16ecf7b51352f2c03bd93ec220822b1f3dfba03"
    "f5acb06c59c2b4927fb852faa07faf4b1852bbb5d06840935e849c4d293d1bad"
    "049dab79c89cc02f1484c437f523e080a75f134917fda752f2d5ca397addfe5d"
    "3045022100f5acb06c59c2b4927fb852faa07faf4b1852bbb5d06840935e849c4d293d1bad0220049dab79c89cc02f1484c437f523e080a75f134917fda752f2d5ca397addfe5d"
    false)
  ;; NIST row 10: F (2 - R changed)
  (nist-vector
    "983a71b9994d95e876d84d28946a041f8f0a3f544cfcc055496580f1dfd4e312a2ad418fe69dbc61db230cc0c0ed97e360abab7d6ff4b81ee970a7e97466acfd9644f828ffec538abc383d0e92326d1c88c55e1f46a668a039beaa1be631a89129938c00a81a3ae46d4aecbf9707f764dbaccea3ef7665e4c4307fa0b0a3075c"
    "04224a4d65b958f6d6afb2904863efd2a734b31798884801fcab5a590f4d6da9de178d51fddada62806f097aa615d33b8f2404e6b1479f5fd4859d595734d6d2b9"
    "87b93ee2fecfda54deb8dff8e426f3c72c8864991f8ec2b3205bb3b416de93d2"
    "4044a24df85be0cc76f21a4430b75b8e77b932a87f51e4eccbc45c263ebf8f66"
    "304502210087b93ee2fecfda54deb8dff8e426f3c72c8864991f8ec2b3205bb3b416de93d202204044a24df85be0cc76f21a4430b75b8e77b932a87f51e4eccbc45c263ebf8f66"
    false)
  ;; NIST row 11: F (3 - S changed)
  (nist-vector
    "4a8c071ac4fd0d52faa407b0fe5dab759f7394a5832127f2a3498f34aac287339e043b4ffa79528faf199dc917f7b066ad65505dab0e11e6948515052ce20cfdb892ffb8aa9bf3f1aa5be30a5bbe85823bddf70b39fd7ebd4a93a2f75472c1d4f606247a9821f1a8c45a6cb80545de2e0c6c0174e2392088c754e9c8443eb5af"
    "0443691c7795a57ead8c5c68536fe934538d46f12889680a9cb6d055a066228369f8790110b3c3b281aa1eae037d4f1234aff587d903d93ba3af225c27ddc9ccac"
    "8acd62e8c262fa50dd9840480969f4ef70f218ebf8ef9584f199031132c6b1ce"
    "cfca7ed3d4347fb2a29e526b43c348ae1ce6c60d44f3191b6d8ea3a2d9c92154"
    "30460221008acd62e8c262fa50dd9840480969f4ef70f218ebf8ef9584f199031132c6b1ce022100cfca7ed3d4347fb2a29e526b43c348ae1ce6c60d44f3191b6d8ea3a2d9c92154"
    false)
  ;; NIST row 12: F (1 - Message changed)
  (nist-vector
    "0a3a12c3084c865daf1d302c78215d39bfe0b8bf28272b3c0b74beb4b7409db0718239de700785581514321c6440a4bbaea4c76fa47401e151e68cb6c29017f0bce4631290af5ea5e2bf3ed742ae110b04ade83a5dbd7358f29a85938e23d87ac8233072b79c94670ff0959f9c7f4517862ff829452096c78f5f2e9a7e4e9216"
    "049157dbfcf8cf385f5bb1568ad5c6e2a8652ba6dfc63bc1753edf5268cb7eb596972570f4313d47fc96f7c02d5594d77d46f91e949808825b3d31f029e8296405"
    "dfaea6f297fa320b707866125c2a7d5d515b51a503bee817de9faa343cc48eeb"
    "8f780ad713f9c3e5a4f7fa4c519833dfefc6a7432389b1e4af463961f09764f2"
    "3046022100dfaea6f297fa320b707866125c2a7d5d515b51a503bee817de9faa343cc48eeb0221008f780ad713f9c3e5a4f7fa4c519833dfefc6a7432389b1e4af463961f09764f2"
    false)
  ;; NIST row 13: F (4 - Q changed)
  (nist-vector
    "785d07a3c54f63dca11f5d1a5f496ee2c2f9288e55007e666c78b007d95cc28581dce51f490b30fa73dc9e2d45d075d7e3a95fb8a9e1465ad191904124160b7c60fa720ef4ef1c5d2998f40570ae2a870ef3e894c2bc617d8a1dc85c3c55774928c38789b4e661349d3f84d2441a3b856a76949b9f1f80bc161648a1cad5588e"
    "04072b10c081a4c1713a294f248aef850e297991aca47fa96a7470abe3b8acfdda9581145cca04a0fb94cedce752c8f0370861916d2a94e7c647c5373ce6a4c8f5"
    "09f5483eccec80f9d104815a1be9cc1a8e5b12b6eb482a65c6907b7480cf4f19"
    "a4f90e560c5e4eb8696cb276e5165b6a9d486345dedfb094a76e8442d026378d"
    "3045022009f5483eccec80f9d104815a1be9cc1a8e5b12b6eb482a65c6907b7480cf4f19022100a4f90e560c5e4eb8696cb276e5165b6a9d486345dedfb094a76e8442d026378d"
    false)
  ;; NIST row 14: F (1 - Message changed)
  (nist-vector
    "76f987ec5448dd72219bd30bf6b66b0775c80b394851a43ff1f537f140a6e7229ef8cd72ad58b1d2d20298539d6347dd5598812bc65323aceaf05228f738b5ad3e8d9fe4100fd767c2f098c77cb99c2992843ba3eed91d32444f3b6db6cd212dd4e5609548f4bb62812a920f6e2bf1581be1ebeebdd06ec4e971862cc42055ca"
    "0409308ea5bfad6e5adf408634b3d5ce9240d35442f7fe116452aaec0d25be8c24f40c93e023ef494b1c3079b2d10ef67f3170740495ce2cc57f8ee4b0618b8ee5"
    "5cc8aa7c35743ec0c23dde88dabd5e4fcd0192d2116f6926fef788cddb754e73"
    "9c9c045ebaa1b828c32f82ace0d18daebf5e156eb7cbfdc1eff4399a8a900ae7"
    "304502205cc8aa7c35743ec0c23dde88dabd5e4fcd0192d2116f6926fef788cddb754e730221009c9c045ebaa1b828c32f82ace0d18daebf5e156eb7cbfdc1eff4399a8a900ae7"
    false)
  ;; NIST row 15: P (0 )
  (nist-vector
    "60cd64b2cd2be6c33859b94875120361a24085f3765cb8b2bf11e026fa9d8855dbe435acf7882e84f3c7857f96e2baab4d9afe4588e4a82e17a78827bfdb5ddbd1c211fbc2e6d884cddd7cb9d90d5bf4a7311b83f352508033812c776a0e00c003c7e0d628e50736c7512df0acfa9f2320bd102229f46495ae6d0857cc452a84"
    "042d98ea01f754d34bbc3003df5050200abf445ec728556d7ed7d5c54c55552b6d9b52672742d637a32add056dfd6d8792f2a33c2e69dafabea09b960bc61e230a"
    "06108e525f845d0155bf60193222b3219c98e3d49424c2fb2a0987f825c17959"
    "62b5cdd591e5b507e560167ba8f6f7cda74673eb315680cb89ccbc4eec477dce"
    "3044022006108e525f845d0155bf60193222b3219c98e3d49424c2fb2a0987f825c17959022062b5cdd591e5b507e560167ba8f6f7cda74673eb315680cb89ccbc4eec477dce"
    true)
  ;; Same valid signature with s replaced by n-s.
  (nist-vector
    "60cd64b2cd2be6c33859b94875120361a24085f3765cb8b2bf11e026fa9d8855dbe435acf7882e84f3c7857f96e2baab4d9afe4588e4a82e17a78827bfdb5ddbd1c211fbc2e6d884cddd7cb9d90d5bf4a7311b83f352508033812c776a0e00c003c7e0d628e50736c7512df0acfa9f2320bd102229f46495ae6d0857cc452a84"
    "042d98ea01f754d34bbc3003df5050200abf445ec728556d7ed7d5c54c55552b6d9b52672742d637a32add056dfd6d8792f2a33c2e69dafabea09b960bc61e230a"
    "06108e525f845d0155bf60193222b3219c98e3d49424c2fb2a0987f825c17959"
    "9d4a32296e1a4af91a9fe9845709083215a086c275c11db969ed0e74101ba783"
    "3045022006108e525f845d0155bf60193222b3219c98e3d49424c2fb2a0987f825c179590221009d4a32296e1a4af91a9fe9845709083215a086c275c11db969ed0e74101ba783"
    true)
  unit)

(include-str cavp-sigver "stdlib/tests/fixtures/ecdsa/cavp-sigver.in")

;; The bytes of `text` from `start` to the next separator or the end.
(define (field-end [text : (& str)] [start : i64]) : i64
  (let
    [end : i64 start]
    (while (and
      (< end (string-length text))
      (!= (string.char-at text end) ' ')
      (!= (string.char-at text end) '\n'))
      (set! end (+ end 1)))
    end))

(define (named-hash [bits : (& str)]) : ecdsa.EcdsaHash
  (if (string.eq bits "384")
    (ecdsa.EcdsaSha384)
    (ecdsa.EcdsaSha256)))

(define (named-curve [bits : (& str)]) : ecdsa.NamedCurve
  (if (string.eq bits "384")
    (ecdsa.Secp384r1)
    (ecdsa.Secp256r1)))

;: NIST CAVP SigVer.rsp, the complete [P-256,SHA-384], [P-384,SHA-256] and
;: [P-384,SHA-384] sections of the archive named at `nist-vectors`. Each line is
;: `curve hash P|F SEC1-key message r s` (fixtures/ecdsa/README.md).
(define (cavp-vectors) : unit
  (let
    [position : i64 0]
    [rows : i64 0]
    [passing : i64 0]
    (while (< position (string-length cavp-sigver))
      (let
        [starts : (Array i64 8) (make-array i64 8)]
        (for [i (iterator.range 0 7)]
          (set! (array-ref starts i) position)
          (set! position (+ 1 (field-end (& cavp-sigver) position))))
        (set! (array-ref starts 7) position)
        (let
          [field
            (lambda ([i : i64]) : String
              (string.slice
                cavp-sigver
                (array-ref starts i)
                (- (- (array-ref starts (+ i 1)) (array-ref starts i)) 1)))]
          [valid : bool (string.eq (& (field 2)) "P")]
          [key-bytes (hex-bytes (field 3))]
          [message (hex-bytes (field 4))]
          [signature (canonical-signature (field 5) (field 6))]
          (match (ecdsa.public-key-parse
            (named-curve (& (field 0)))
            (buf.as-bytes (& key-bytes)))
            [(PublicKeyErr _)
              (test.assert-true (not valid) "CAVP key validation")]
            [(PublicKeyOk key)
              (expect-result
                (ecdsa.verify
                  (& key)
                  (named-hash (& (field 1)))
                  (buf.as-bytes (& message))
                  (buf.as-bytes (& signature)))
                valid)])
          (set! rows (+ rows 1))
          (when valid (set! passing (+ passing 1))))))
    (test.assert-i64-eq rows 45 "CAVP rows")
    (test.assert-i64-eq passing 9 "CAVP passing rows")))

(define (p384-key) : String
  "04ec3a4e415b4e19a4568618029f427fa5da9a8bc4ae92e02e06aae5286b300c64def8f0ea9055866064a254515480bc138015d9b72d7d57244ea8ef9ac0c621896708a59367f9dfb9f54ca84b3f1c9db1288b231c3ae0d4fe7344fd2533264720")

(define (p384-row
  [hash : ecdsa.EcdsaHash]
  [message : (& str)]
  [r : String]
  [s : String]
  [valid : bool]) : unit
  (let
    [key (parse-key (ecdsa.Secp384r1) (p384-key))]
    [signature (canonical-signature r s)]
    (expect-result
      (ecdsa.verify
        (& key)
        hash
        (buf.str-as-bytes message)
        (buf.as-bytes (& signature)))
      valid)))

;: RFC 6979 A.2.6 (P-384) with SHA-256 and SHA-384, then every rejection the
;: scalar range, the curve, the hash and the encoding are responsible for.
(define (p384-vectors) : unit
  (let
    [r384
      "94edbb92a5ecb8aad4736e56c691916b3f88140666ce9fa73d64c4ea95ad133c81a648152e44acf96e36dd1e80fabe46"]
    [s384
      "99ef4aeb15f178cea1fe40db2603138f130e740a19624526203b6351d0a3a94fa329c145786e679e7b82c71a38628ac8"]
    [r256
      "21b13d1e013c7fa1392d03c5f99af8b30c570c6f98d4ea8e354b63a21d3daa33bde1e888e63355d92fa2b3c36d8fb2cd"]
    [s256
      "f3aa443fb107745bf4bd77cb3891674632068a10ca67e3d45db2266fa7d1feebefdc63eccd1ac42ec0cb8668a4fa0ab0"]
    [n
      "ffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77aecec196accc52973"]
    [above-n
      "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"]
    [copy
      (lambda ([text : (& str)]) : String
        (string.copy text))]
    (p384-row (ecdsa.EcdsaSha384) "sample" (copy (& r384)) (copy (& s384)) true)
    (p384-row (ecdsa.EcdsaSha256) "sample" (copy (& r256)) (copy (& s256)) true)
    (p384-row
      (ecdsa.EcdsaSha384)
      "test"
      "8203b63d3c853e8d77227fb377bcf7b7b772e97892a80f36ab775d509d7a5feb0542a7f0812998da8f1dd3ca3cf023db"
      "ddd0760448d42d8a43af45af836fce4de8be06b485e9b61b827c2f13173923e06a739f040649a667bf3b828246baa5a5"
      true)
    ;; The other hash, another message and swapped scalars.
    (p384-row
      (ecdsa.EcdsaSha256)
      "sample"
      (copy (& r384))
      (copy (& s384))
      false)
    (p384-row
      (ecdsa.EcdsaSha384)
      "sample"
      (copy (& r256))
      (copy (& s256))
      false)
    (p384-row (ecdsa.EcdsaSha384) "test" (copy (& r384)) (copy (& s384)) false)
    (p384-row
      (ecdsa.EcdsaSha384)
      "sample"
      (copy (& s384))
      (copy (& r384))
      false)
    ;; r and s outside 1..n-1.
    (p384-row (ecdsa.EcdsaSha384) "sample" "00" (copy (& s384)) false)
    (p384-row (ecdsa.EcdsaSha384) "sample" (copy (& r384)) "00" false)
    (p384-row (ecdsa.EcdsaSha384) "sample" (copy (& n)) (copy (& s384)) false)
    (p384-row (ecdsa.EcdsaSha384) "sample" (copy (& r384)) (copy (& n)) false)
    (p384-row
      (ecdsa.EcdsaSha384)
      "sample"
      (copy (& above-n))
      (copy (& s384))
      false)
    (p384-row
      (ecdsa.EcdsaSha384)
      "sample"
      (copy (& r384))
      (copy (& above-n))
      false)
    ;; Every single-bit change of one octet, and every truncation.
    (let
      [key (parse-key (ecdsa.Secp384r1) (p384-key))]
      [der (canonical-signature (copy (& r384)) (copy (& s384)))]
      (for [at (iterator.range 0 (buf.length (& der)))]
        (let
          [changed
            (buf.set!
              (buf.from-bytes (buf.as-bytes (& der)))
              at
              (bit-xor (buf.ref (& der) at) (cast 1 : u8)))]
          (expect-result
            (ecdsa.verify
              (& key)
              (ecdsa.EcdsaSha384)
              (buf.str-as-bytes "sample")
              (buf.as-bytes (& changed)))
            false)
          (expect-result
            (ecdsa.verify
              (& key)
              (ecdsa.EcdsaSha384)
              (buf.str-as-bytes "sample")
              (buf.bytes-slice-view (buf.as-bytes (& der)) 0 at))
            false))))
    ;; A P-384 signature under a P-256 key is too wide for its scalars.
    (let
      [other (public-key (rfc-key))]
      [signature (canonical-signature (copy (& r384)) (copy (& s384)))]
      (expect-result
        (ecdsa.verify
          (& other)
          (ecdsa.EcdsaSha384)
          (buf.str-as-bytes "sample")
          (buf.as-bytes (& signature)))
        false))))

;: RFC 6979 A.2.5 with SHA-384: the leftmost 256 bits of the digest count.
(define (p256-sha384-vector) : unit
  (let
    [key (public-key (rfc-key))]
    [signature
      (canonical-signature
        "0eafea039b20e9b42309fb1d89e213057cbf973dc0cfc8f129edddc800ef7719"
        "4861f0491e6998b9455193e34e7b0d284ddd7149a74b95b9261f13abde940954")]
    (expect-result
      (ecdsa.verify
        (& key)
        (ecdsa.EcdsaSha384)
        (buf.str-as-bytes "sample")
        (buf.as-bytes (& signature)))
      true)
    (expect-result
      (verify-sha256
        (& key)
        (buf.str-as-bytes "sample")
        (buf.as-bytes (& signature)))
      false)))

(define (expect-key-error [curve : ecdsa.NamedCurve] [hex : String]) : unit
  (let
    [encoded (hex-bytes hex)]
    (match (ecdsa.public-key-parse curve (buf.as-bytes (& encoded)))
      [(PublicKeyErr _) unit]
      [(PublicKeyOk _) (test.assert-true false "invalid SEC1 key accepted")])))

;: Points off the curve, at infinity, above p, compressed, or of the other curve.
(define (p384-key-rejections) : unit
  (expect-key-error
    (ecdsa.Secp384r1)
    "04ec3a4e415b4e19a4568618029f427fa5da9a8bc4ae92e02e06aae5286b300c64def8f0ea9055866064a254515480bc138015d9b72d7d57244ea8ef9ac0c621896708a59367f9dfb9f54ca84b3f1c9db1288b231c3ae0d4fe7344fd2533264721")
  (expect-key-error (ecdsa.Secp384r1) "00")
  (expect-key-error
    (ecdsa.Secp384r1)
    "04000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")
  (expect-key-error
    (ecdsa.Secp384r1)
    "04fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffff8015d9b72d7d57244ea8ef9ac0c621896708a59367f9dfb9f54ca84b3f1c9db1288b231c3ae0d4fe7344fd2533264720")
  (expect-key-error
    (ecdsa.Secp384r1)
    "02ec3a4e415b4e19a4568618029f427fa5da9a8bc4ae92e02e06aae5286b300c64def8f0ea9055866064a254515480bc13")
  (expect-key-error (ecdsa.Secp384r1) (rfc-key))
  (expect-key-error (ecdsa.Secp256r1) (p384-key)))

(define (run-tests) : unit
  (cfg
    compile-profile
    (let
      [before : i64 (profile.alloc-total)]
      [control : buf.ByteBuf (buf.with-capacity 1)]
      (test.assert-true
        (> (profile.alloc-total) before)
        "allocation counters active")
      (test.assert-i64-eq (buf.capacity (& control)) 1 "positive control"))
    unit)
  (rfc-vectors)
  (nist-vectors)
  (der-mutations)
  (integer-boundaries 32)
  (integer-boundaries 48)
  (verification-edges)
  (key-boundaries)
  (cavp-vectors)
  (p384-vectors)
  (p256-sha384-vector)
  (p384-key-rejections))

(cfg test (test p256-ecdsa-rfc (rfc-vectors)))

(cfg test (test p256-ecdsa-nist (nist-vectors)))

(cfg test (test p256-ecdsa-der (der-mutations)))

(cfg test (test ecdsa-integers (integer-boundaries 32) (integer-boundaries 48)))

(cfg test (test p256-ecdsa-edges (verification-edges)))

(cfg test (test p256-ecdsa-keys (key-boundaries)))

(cfg test (test ecdsa-cavp (cavp-vectors)))

(cfg test (test p384-ecdsa (p384-vectors) (p384-key-rejections)))

(cfg test (test p256-ecdsa-sha384 (p256-sha384-vector)))

(define (main) : i64
  (run-tests)
  42)