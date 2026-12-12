;; Field, scalar, point and SEC1 codec checks for P-256 (#7665) and P-384.
;; Expected values were computed independently with exact integer arithmetic and
;; checked in; the ECDSA row is RFC 6979 A.2.5 (P-256, SHA-256, message
;; "sample"). `crypto_ecdsa_api.tl` holds the P-384 signature vectors.
(import stdlib.byte_buf)
(import stdlib.crypto_p256 as p256)
(import stdlib.crypto_p384 as p384)
(import stdlib.crypto_prime_curve as prime_curve)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)
(import stdlib.text_buf)

(define (hex-nibble [c : char]) : i64
  (cond
    [(and (>= c '0') (<= c '9')) (- (cast c : i64) (cast '0' : i64))]
    [(and (>= c 'a') (<= c 'f')) (+ 10 (- (cast c : i64) (cast 'a' : i64)))]
    [else -1]))

(define (hex-bytes [hex : String]) : byte_buf.ByteBuf
  (let
    [length : i64 (string.string-length hex)]
    [out : byte_buf.ByteBuf (byte_buf.with-capacity (/ length 2))]
    [index : i64 0]
    (while (< index length)
      (let
        [high : i64 (hex-nibble (string.string-ref hex index))]
        [low : i64 (hex-nibble (string.string-ref hex (+ index 1)))]
        (test.assert-true
          (and (>= high 0) (>= low 0))
          "curve fixture hex digit")
        (set! out (byte_buf.push out (cast (+ (* high 16) low) : u8)))
        (set! index (+ index 2))))
    out))

(define (bytes-hex [buf : byte_buf.ByteBuf]) : String
  (let
    [digits : String "0123456789abcdef"]
    [out : text_buf.TextBuf (text_buf.empty)]
    [index : i64 0]
    (while (< index (byte_buf.length (& buf)))
      (let
        [byte : i64 (cast (byte_buf.get (& buf) index (cast 0 : u8)) : i64)]
        (text_buf.append! out (string.substring (& digits) (/ byte 16) 1))
        (text_buf.append! out (string.substring (& digits) (% byte 16) 1))
        (set! index (+ index 1))))
    (text_buf.render out)))

;; `crypto_prime_curve` takes its operands by reference and each modulus or
;; curve explicitly. These by-value forms fix P-256.
(define (field-modulus) : prime_curve.Modulus
  (p256.curve).field)

(define (order-modulus) : prime_curve.Modulus
  (p256.curve).order)

(define (zero-residue) : prime_curve.Residue
  (prime_curve.Residue (make-array u32 12)))

(define (residue-eq? [a : prime_curve.Residue] [b : prime_curve.Residue]) : bool
  (= (prime_curve.limbs-compare (& a.limbs) (& b.limbs)) 0))

(define (residue-zero? [a : prime_curve.Residue]) : bool
  (prime_curve.limbs-zero? (& a.limbs)))

(define (field-add [a : prime_curve.Residue] [b : prime_curve.Residue]) : prime_curve.Residue
  (prime_curve.add (& a) (& b) (& (field-modulus))))

(define (field-sub [a : prime_curve.Residue] [b : prime_curve.Residue]) : prime_curve.Residue
  (prime_curve.subtract (& a) (& b) (& (field-modulus))))

(define (field-mul [a : prime_curve.Residue] [b : prime_curve.Residue]) : prime_curve.Residue
  (prime_curve.multiply (& a) (& b) (& (field-modulus))))

(define (field-negate [a : prime_curve.Residue]) : prime_curve.Residue
  (field-sub (zero-residue) a))

(define (field-invert [a : prime_curve.Residue]) : prime_curve.ResidueResult
  (prime_curve.invert (& a) (& (field-modulus))))

(define (scalar-add [a : prime_curve.Residue] [b : prime_curve.Residue]) : prime_curve.Residue
  (prime_curve.add (& a) (& b) (& (order-modulus))))

(define (scalar-mul [a : prime_curve.Residue] [b : prime_curve.Residue]) : prime_curve.Residue
  (prime_curve.multiply (& a) (& b) (& (order-modulus))))

(define (scalar-invert [a : prime_curve.Residue]) : prime_curve.ResidueResult
  (prime_curve.invert (& a) (& (order-modulus))))

(define (scalar-from-bytes [bytes : (& bytes)]) : prime_curve.ResidueResult
  (prime_curve.residue-from-bytes bytes 0 (& (order-modulus))))

(define (scalar-from-bytes-reduced [bytes : (& bytes)]) : prime_curve.ResidueResult
  (prime_curve.residue-from-bytes-reduced bytes (& (order-modulus))))

;; A field element's canonical value modulo n, as ECDSA reduces x.
(define (scalar-from-field [a : prime_curve.Residue]) : prime_curve.Residue
  (let
    [value
      (prime_curve.reduce-once
        (prime_curve.from-montgomery (& a) (& (field-modulus)))
        (& (order-modulus)))]
    (prime_curve.to-montgomery (& value) (& (order-modulus)))))

(define (point-generator) : prime_curve.Point
  (prime_curve.point-from-public
    (& (prime_curve.generator (& (p256.curve))))
    (& (p256.curve))))

(define (point-identity) : prime_curve.Point
  (prime_curve.point-identity (& (p256.curve))))

(define (point-identity? [a : prime_curve.Point]) : bool
  (prime_curve.limbs-zero? (& a.z.limbs)))

(define (point-negate [a : prime_curve.Point]) : prime_curve.Point
  (prime_curve.Point a.x (field-negate a.y) a.z))

;; Projective equality: X1 Z2 = X2 Z1 and Y1 Z2 = Y2 Z1.
(define (point-eq? [a : prime_curve.Point] [b : prime_curve.Point]) : bool
  (and
    (residue-eq? (field-mul a.x b.z) (field-mul b.x a.z))
    (residue-eq? (field-mul a.y b.z) (field-mul b.y a.z))))

(define (point-add [a : prime_curve.Point] [b : prime_curve.Point]) : prime_curve.Point
  (prime_curve.point-add (& a) (& b) (& (p256.curve))))

(define (point-double [a : prime_curve.Point]) : prime_curve.Point
  (prime_curve.point-double (& a) (& (p256.curve))))

(define (public-double-mul
  [u : prime_curve.Residue]
  [v : prime_curve.Residue]
  [q : prime_curve.Point]) : prime_curve.Point
  (prime_curve.public-double-mul (& u) (& v) (& q) (& (p256.curve))))

;; `[k]P` through the only public multiplication.
(define (public-mul [k : prime_curve.Residue] [a : prime_curve.Point]) : prime_curve.Point
  (public-double-mul (zero-residue) k a))

(define (point-to-public [a : prime_curve.Point]) : prime_curve.PublicPointResult
  (prime_curve.point-to-public (& a) (& (p256.curve))))

(define (kind-code [kind : prime_curve.CurveErrorKind]) : i64
  (match kind
    [(InvalidLength) 1]
    [(NonCanonical) 2]
    [(Zero) 3]
    [(InvalidPrefix) 4]
    [(NotOnCurve) 5]
    [(Infinity) 6]))

(define (residue [hex : String] [modulus : (& prime_curve.Modulus)]) : prime_curve.Residue
  (let
    [buf : byte_buf.ByteBuf (hex-bytes hex)]
    (match (prime_curve.residue-from-bytes
      (byte_buf.as-bytes (& buf))
      0
      modulus)
      [(ResidueOk value) value]
      [(ResidueErr _) (io.panic "residue fixture rejected")])))

(define (field [hex : String]) : prime_curve.Residue
  (residue hex (& (field-modulus))))

(define (scalar [hex : String]) : prime_curve.Residue
  (residue hex (& (order-modulus))))

(define (curve-point [hex : String] [curve : (& prime_curve.Curve)]) : prime_curve.Point
  (let
    [buf : byte_buf.ByteBuf (hex-bytes hex)]
    (match (prime_curve.public-point-parse (byte_buf.as-bytes (& buf)) curve)
      [(PublicPointOk value) (prime_curve.point-from-public (& value) curve)]
      [(PublicPointErr _) (io.panic "point fixture rejected")])))

(define (point [hex : String]) : prime_curve.Point
  (curve-point hex (& (p256.curve))))

(define (expect-residue
  [value : prime_curve.Residue]
  [hex : String]
  [message : String]
  [modulus : (& prime_curve.Modulus)]) : unit
  (test.assert-true
    (string.eq
      (bytes-hex (prime_curve.push-residue (byte_buf.new) (& value) modulus))
      hex)
    message))

(define (expect-field
  [value : prime_curve.Residue]
  [hex : String]
  [message : String]) : unit
  (expect-residue value hex message (& (field-modulus))))

(define (expect-scalar
  [value : prime_curve.Residue]
  [hex : String]
  [message : String]) : unit
  (expect-residue value hex message (& (order-modulus))))

;: The SEC1 encoding of a non-identity point.
(define (expect-curve-point
  [value : prime_curve.Point]
  [hex : String]
  [message : String]
  [curve : (& prime_curve.Curve)]) : unit
  (match (prime_curve.point-to-public (& value) curve)
    [(PublicPointOk public)
      (test.assert-true
        (string.eq
          (bytes-hex (prime_curve.public-point-to-bytes (& public) curve))
          hex)
        message)]
    [(PublicPointErr _) (test.assert-true false message)]))

(define (expect-point
  [value : prime_curve.Point]
  [hex : String]
  [message : String]) : unit
  (expect-curve-point value hex message (& (p256.curve))))

(define (expect-field-error [hex : String] [kind : i64] [message : String]) : unit
  (let
    [buf : byte_buf.ByteBuf (hex-bytes hex)]
    (expect-scalar-error
      (prime_curve.residue-from-bytes
        (byte_buf.as-bytes (& buf))
        0
        (& (field-modulus)))
      kind
      message)))

(define (expect-scalar-error
  [result : prime_curve.ResidueResult]
  [kind : i64]
  [message : String]) : unit
  (match result
    [(ResidueOk _) (test.assert-true false message)]
    [(ResidueErr error)
      (test.assert-i64-eq (kind-code error.kind) kind message)]))

(define (expect-curve-point-error
  [hex : String]
  [kind : i64]
  [offset : i64]
  [message : String]
  [curve : (& prime_curve.Curve)]) : unit
  (let
    [buf : byte_buf.ByteBuf (hex-bytes hex)]
    (match (prime_curve.public-point-parse (byte_buf.as-bytes (& buf)) curve)
      [(PublicPointOk _) (test.assert-true false message)]
      [(PublicPointErr error)
        (test.assert-i64-eq
          (kind-code error.kind)
          kind
          (string.copy (& message)))
        (test.assert-i64-eq error.offset offset message)])))

;: P-256 goes through `crypto_p256`'s own eight-limb codec.
(define (expect-point-error
  [hex : String]
  [kind : i64]
  [offset : i64]
  [message : String]) : unit
  (let
    [buf : byte_buf.ByteBuf (hex-bytes hex)]
    (match (p256.public-point-parse (byte_buf.as-bytes (& buf)))
      [(OkP256PublicPoint _) (test.assert-true false message)]
      [(ErrP256PublicPoint error)
        (test.assert-i64-eq
          (kind-code error.kind)
          kind
          (string.copy (& message)))
        (test.assert-i64-eq error.offset offset message)])))

(define (field-tests) : unit
  (let
    [a : prime_curve.Residue
      (field "48411b1216cdf2be402992361d82d5f9893e62607988edcc12a7ea5f814691d2")]
    [b : prime_curve.Residue
      (field "6b26356e67fb53504d03b2880a11ea1c2dbcdaf47680e6d3b16ad6ee5a6680b7")]
    [p-minus-1 : prime_curve.Residue
      (field "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe")]
    [zero : prime_curve.Residue
      (field "0000000000000000000000000000000000000000000000000000000000000000")]
    [one : prime_curve.Residue
      (field "0000000000000000000000000000000000000000000000000000000000000001")]
    (expect-field
      (field-add a b)
      "b36750807ec9460e8d2d44be2794c015b6fb3d54f009d49fc412c14ddbad1289"
      "field add")
    (expect-field
      (field-sub a b)
      "dd1ae5a2aed29f6ef325dfae1370ebdd5b81876d030806f8613d137126e0111a"
      "field sub")
    (expect-field
      (field-mul a b)
      "2f22126b2eacc85a88ca55ec31959e0968d85aa7a0bdaa2faf25636b4443b1b7"
      "field mul")
    (expect-field
      (field-mul a a)
      "b32d79857b315c9ffba61786d95cf7877c16d88308a83fbb2c99df9b87868825"
      "field square")
    (expect-field
      (field-negate a)
      "b7bee4ece9320d42bfd66dc9e27d2a0676c19da086771233ed5815a07eb96e2d"
      "field negate")
    (match (field-invert a)
      [(ResidueOk inverse)
        (expect-field
          inverse
          "e735f7483530bbcdf9ca06782f2ca4e34b412c2b26b810ba8a0868e4da69b62b"
          "field invert")]
      [(ResidueErr _) (test.assert-true false "field invert")])
    ;; Carry and reduction edges.
    (expect-field
      (field-add p-minus-1 p-minus-1)
      "ffffffff00000001000000000000000000000000fffffffffffffffffffffffd"
      "(p-1)+(p-1)")
    (expect-field
      (field-mul p-minus-1 p-minus-1)
      "0000000000000000000000000000000000000000000000000000000000000001"
      "(p-1)^2")
    (expect-field
      (field-sub zero one)
      "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe"
      "0-1")
    (expect-field
      (field-add p-minus-1 one)
      "0000000000000000000000000000000000000000000000000000000000000000"
      "(p-1)+1")
    (test.assert-true (residue-zero? (field-negate zero)) "-0")
    (match (field-invert p-minus-1)
      [(ResidueOk inverse)
        (expect-field
          inverse
          "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe"
          "invert p-1")]
      [(ResidueErr _) (test.assert-true false "invert p-1")])
    (match (field-invert zero)
      [(ResidueOk _) (test.assert-true false "invert 0 must fail")]
      [(ResidueErr error)
        (test.assert-i64-eq (kind-code error.kind) 3 "invert 0 is Zero")])
    ;; Canonical parsing: 0, 1 and p-1 are elements; p and above are not.
    (expect-field-error
      "ffffffff00000001000000000000000000000000ffffffffffffffffffffffff"
      2
      "p is not canonical")
    (expect-field-error
      "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
      2
      "2^256-1 is not canonical")
    (expect-field-error "00" 1 "short field element")
    ;; An element is read at an offset and may not run past the input.
    (let
      [shifted
        (hex-bytes
          "0048411b1216cdf2be402992361d82d5f9893e62607988edcc12a7ea5f814691d2")]
      (match (prime_curve.residue-from-bytes
        (byte_buf.as-bytes (& shifted))
        1
        (& (field-modulus)))
        [(ResidueOk value)
          (test.assert-true (residue-eq? value a) "field element at offset 1")]
        [(ResidueErr _) (test.assert-true false "field element at offset 1")])
      (for [offset (iterator.range 2 35)]
        (expect-scalar-error
          (prime_curve.residue-from-bytes
            (byte_buf.as-bytes (& shifted))
            offset
            (& (field-modulus)))
          1
          "field element past the end"))
      (expect-scalar-error
        (prime_curve.residue-from-bytes
          (byte_buf.as-bytes (& shifted))
          -1
          (& (field-modulus)))
        1
        "negative offset"))))

(define (scalar-tests) : unit
  (let
    [a : prime_curve.Residue
      (scalar
        "a215eb57e3f19a196650589bf20d79966ee104434b77f2d8cbffc4ff75abc144")]
    [b : prime_curve.Residue
      (scalar
        "7d750e4b0d1a2ceaea1a85c7c1d9d4cb43d25b2c550e6ff6c0571526aa520f23")]
    [n-minus-1 : prime_curve.Residue
      (scalar
        "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550")]
    [n-buf : byte_buf.ByteBuf
      (hex-bytes
        "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")]
    [max-buf : byte_buf.ByteBuf
      (hex-bytes
        "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")]
    [zero-buf : byte_buf.ByteBuf
      (hex-bytes
        "0000000000000000000000000000000000000000000000000000000000000000")]
    (expect-scalar
      (scalar-mul a b)
      "f88fe83246df1125697106599c2be92f6d2be0f4b68c0f220d9b3733061e49ff"
      "scalar mul")
    (expect-scalar
      (scalar-add a b)
      "1f8af9a3f10bc703506ade63b3e74e61f5cc64c1f96ec44a989d0f63239aab16"
      "scalar add")
    (match (scalar-invert b)
      [(ResidueOk inverse)
        (expect-scalar
          inverse
          "28eb6975e2c59d27f49d55d46b00036fd740d30d89024f95c0813beeb693616b"
          "scalar invert")]
      [(ResidueErr _) (test.assert-true false "scalar invert")])
    (expect-scalar
      (scalar-mul n-minus-1 n-minus-1)
      "0000000000000000000000000000000000000000000000000000000000000001"
      "(n-1)^2")
    (expect-scalar-error
      (scalar-from-bytes (byte_buf.as-bytes (& n-buf)))
      2
      "n is not canonical")
    (expect-scalar-error
      (scalar-from-bytes (byte_buf.as-bytes (& max-buf)))
      2
      "2^256-1 is not canonical")
    (expect-scalar-error
      (prime_curve.nonzero-from-bytes
        (byte_buf.as-bytes (& zero-buf))
        (& (order-modulus)))
      3
      "zero is rejected where nonzero is required")
    (expect-scalar-error (scalar-invert (zero-residue)) 3 "invert 0")
    (match (scalar-from-bytes (byte_buf.as-bytes (& zero-buf)))
      [(ResidueOk zero) (test.assert-true (residue-zero? zero) "0 is a scalar")]
      [(ResidueErr _) (test.assert-true false "0 is a scalar")])
    (match (scalar-from-bytes-reduced (byte_buf.as-bytes (& max-buf)))
      [(ResidueOk reduced)
        (expect-scalar
          reduced
          "00000000ffffffff00000000000000004319055258e8617b0c46353d039cdaae"
          "2^256-1 mod n")]
      [(ResidueErr _) (test.assert-true false "reduced parse")])
    (match (scalar-from-bytes-reduced (byte_buf.as-bytes (& n-buf)))
      [(ResidueOk reduced) (test.assert-true (residue-zero? reduced) "n mod n")]
      [(ResidueErr _) (test.assert-true false "reduced parse of n")])
    (expect-scalar
      (scalar-from-field
        (field
          "ffffffff00000001000000000000000000000000fffffffffffffffffffffffe"))
      "000000000000000000000000000000004319055358e8617b0c46353d039cdaad"
      "(p-1) mod n")))

(define (point-tests) : unit
  (let
    [g : prime_curve.Point (point-generator)]
    [identity : prime_curve.Point (point-identity)]
    [g2 : prime_curve.Point
      (point
        "047cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc4766997807775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1")]
    [neg-g : prime_curve.Point
      (point
        "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296b01cbd1c01e58065711814b583f061e9d431cca994cea1313449bf97c840ae0a")]
    [q : prime_curve.Point
      (point
        "04fa59032e7b1a06e0d40ba1803b93a914699367fd1490fb1b7e9f33af73acc218cb3555a283e64667108d9e434b2e6887fdaf78034a888b136fb5eb837136ba0e")]
    (expect-point
      g
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
      "generator")
    (expect-point
      (point-double g)
      "047cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc4766997807775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1"
      "double G")
    (expect-point
      (point-add g g)
      "047cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc4766997807775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1"
      "G + G")
    (expect-point
      (point-add g2 g)
      "045ecbe4d1a6330a44c8f7ef951d4bf165e6c6b721efada985fb41661bc6e7fd6c8734640c4998ff7e374b06ce1a64a2ecd82ab036384fb83d9a79b127a27d5032"
      "2G + G")
    (expect-point
      (point-add g identity)
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
      "G + O")
    (expect-point
      (point-add identity g)
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
      "O + G")
    (expect-point
      (point-negate g)
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296b01cbd1c01e58065711814b583f061e9d431cca994cea1313449bf97c840ae0a"
      "-G")
    (test.assert-true (point-identity? (point-add g neg-g)) "G + -G")
    (test.assert-true (point-identity? (point-double identity)) "2O")
    (test.assert-true (point-identity? (point-add identity identity)) "O + O")
    (test.assert-true (point-eq? (point-double q) (point-add q q)) "2Q = Q + Q")
    (test.assert-true (point-eq? (point-add g q) (point-add q g)) "commutative")
    (test.assert-true
      (point-eq? (point-add (point-add g q) g2) (point-add g (point-add q g2)))
      "associative")
    (test.assert-true (not (point-eq? g identity)) "G is not O")
    (match (point-to-public identity)
      [(PublicPointOk _) (test.assert-true false "O has no affine form")]
      [(PublicPointErr error)
        (test.assert-i64-eq (kind-code error.kind) 6 "O is Infinity")])
    ;; Public multiplication: 0, 1, 2, n-1, and the generator's order.
    (test.assert-true (point-identity? (public-mul (zero-residue) g)) "[0]G")
    (expect-point
      (public-mul
        (scalar
          "0000000000000000000000000000000000000000000000000000000000000001")
        g)
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
      "[1]G")
    (expect-point
      (public-mul
        (scalar
          "0000000000000000000000000000000000000000000000000000000000000002")
        g)
      "047cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc4766997807775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1"
      "[2]G")
    (expect-point
      (public-mul
        (scalar
          "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550")
        g)
      "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296b01cbd1c01e58065711814b583f061e9d431cca994cea1313449bf97c840ae0a"
      "[n-1]G")
    (test.assert-true
      (point-identity?
        (point-add
          (public-mul
            (scalar
              "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550")
            g)
          g))
      "[n]G = O")
    (test.assert-true
      (point-identity?
        (public-mul
          (scalar
            "a215eb57e3f19a196650589bf20d79966ee104434b77f2d8cbffc4ff75abc144")
          identity))
      "[k]O")
    (expect-point
      (public-double-mul
        (scalar
          "410a29f5b06143c4ed6c3a1c8113328a07f411b2dd478cff888daf93b24588df")
        (scalar
          "53fbb36e8e0688121c5b4cd2181a74e6cf2ae2cbf9743149a7f415c0a3599996")
        q)
      "044d87f83a79c1e3eb43ab99960896f0fabba2a57f695e8ca4104b52323cede848092ed637b728439e577eb46f09ee8edf8bf9724e170b42026d710d82b48a499f"
      "[u]G + [v]Q")
    (test.assert-true
      (point-identity? (public-double-mul (zero-residue) (zero-residue) q))
      "[0]G + [0]Q")))

;: RFC 6979 A.2.5: the published P-256 key and SHA-256 "sample" signature
;: verify through the scalar operations and the double multiplication.
(define (ecdsa-vector-test) : unit
  (let
    [digest-buf : byte_buf.ByteBuf
      (hex-bytes
        "af2bdbe1aa9b6ec1e2ade1d694f41fc71a831d0268e9891562113d8a62add1bf")]
    [r : prime_curve.Residue
      (scalar
        "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716")]
    [s : prime_curve.Residue
      (scalar
        "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8")]
    [public : prime_curve.Point
      (point
        "0460fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb67903fe1008b8bc99a41ae9e95628bc64f2f1b20c2d7e9f5177a3c294d4462299")]
    (match (scalar-from-bytes-reduced (byte_buf.as-bytes (& digest-buf)))
      [(ResidueErr _) (test.assert-true false "digest scalar")]
      [(ResidueOk e)
        (match (scalar-invert s)
          [(ResidueErr _) (test.assert-true false "s inverse")]
          [(ResidueOk w)
            (match (point-to-public
              (public-double-mul (scalar-mul e w) (scalar-mul r w) public))
              [(PublicPointErr _) (test.assert-true false "R is O")]
              [(PublicPointOk big-r)
                (test.assert-true
                  (residue-eq? (scalar-from-field big-r.x) r)
                  "RFC 6979 A.2.5 signature verifies")])])])))

(define (codec-tests) : unit
  (let
    [g-buf : byte_buf.ByteBuf
      (hex-bytes
        "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5")]
    (match (p256.public-point-parse (byte_buf.as-bytes (& g-buf)))
      [(OkP256PublicPoint public)
        (test.assert-true
          (string.eq
            (bytes-hex (p256.public-point-to-bytes public))
            "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5")
          "SEC1 round trip")]
      [(ErrP256PublicPoint _) (test.assert-true false "SEC1 generator")]))
  (expect-point-error "04" 1 1 "short point")
  (expect-point-error "00" 1 1 "infinity encoding")
  (expect-point-error
    "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f500"
    1
    66
    "trailing byte")
  (expect-point-error
    "0248411b1216cdf2be402992361d82d5f9893e62607988edcc12a7ea5f814691d2"
    1
    33
    "compressed length")
  (expect-point-error
    "0348411b1216cdf2be402992361d82d5f9893e62607988edcc12a7ea5f814691d26b26356e67fb53504d03b2880a11ea1c2dbcdaf47680e6d3b16ad6ee5a6680b7"
    4
    0
    "wrong prefix 0x03")
  (expect-point-error
    "04ffffffff00000001000000000000000000000000ffffffffffffffffffffffff4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
    2
    1
    "X = p")
  (expect-point-error
    "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296ffffffff00000001000000000000000000000000ffffffffffffffffffffffff"
    2
    33
    "Y = p")
  (expect-point-error
    "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f6"
    5
    0
    "off-curve point"))

;; P-384 rows, computed the same way as the P-256 ones.
(define (p384-tests) : unit
  (let
    [curve (p384.curve)]
    [a
      (residue
        "1f40fc92da241694750979ee6cf582f2d5d7d28e18335de05abc54d0560e0f5302860c652bf08d560252aa5e74210546"
        (& curve.field))]
    [b
      (residue
        "5267768822ee624d48fce15ec5ca79cbd602cb7f4c2157a516556991f22ef8c7b5ef7b18d1ff41c59370efb0858651d4"
        (& curve.field))]
    [p-minus-1
      (residue
        "fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000fffffffe"
        (& curve.field))]
    [u
      (residue
        "58007911bf9f66711ef65e807b26c396a2d6fb464f4381520c5d4a575dbb81510f79d35e349604128a771acf2a117a2a"
        (& curve.order))]
    [v
      (residue
        "7b0776dbac74a9abb8a0d0119c73ae82efbb1b95af009f0669e2b52c9664f7fbb458ddf3abd7ccf0617ab69362a13ade"
        (& curve.order))]
    [n-minus-1
      (residue
        "ffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77aecec196accc52972"
        (& curve.order))]
    [g
      (prime_curve.point-from-public
        (& (prime_curve.generator (& curve)))
        (& curve))]
    [q
      (curve-point
        "047027b5dd5f4544dcd2ede5f7a51aef8a78dc5feecf487ea124c4e5f007a2404d5e672f6411439da5b368c6c47b08332b8b826c2ff881d1a578d3e204e0d3d687c8ac10d37b340a17b055cd8c7f40e596802d51373d23521f2bcd8bcd766a39bf"
        (& curve))]
    (expect-residue
      (prime_curve.multiply (& a) (& b) (& curve.field))
      "f4af4ec437fbb7043935f08f995d9a1b56a2622144ae0e648ae4a207515eadd23772faef99a160ac70bd261dc422ef45"
      "P-384 field mul"
      (& curve.field))
    (expect-residue
      (prime_curve.add (& a) (& b) (& curve.field))
      "71a8731afd1278e1be065b4d32bffcbeabda9e0d6454b5857111be62483d081ab875877dfdefcf1b95c39a0ef9a7571a"
      "P-384 field add"
      (& curve.field))
    (expect-residue
      (prime_curve.subtract (& a) (& b) (& curve.field))
      "ccd9860ab735b4472c0c988fa72b0926ffd5070ecc12063b4466eb3e63df168a4c96914b59f14b906ee1baaeee9ab371"
      "P-384 field sub"
      (& curve.field))
    (expect-residue
      (prime_curve.add (& p-minus-1) (& p-minus-1) (& curve.field))
      "fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000fffffffd"
      "P-384 (p-1)+(p-1)"
      (& curve.field))
    (expect-residue
      (prime_curve.multiply (& p-minus-1) (& p-minus-1) (& curve.field))
      "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
      "P-384 (p-1)^2"
      (& curve.field))
    (expect-residue
      (prime_curve.multiply (& n-minus-1) (& n-minus-1) (& curve.order))
      "000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001"
      "P-384 (n-1)^2"
      (& curve.order))
    (match (prime_curve.invert (& a) (& curve.field))
      [(ResidueOk inverse)
        (expect-residue
          inverse
          "36be7cc31826562d0f8713ded0a2dbffd2d8a65c8af8daa4c20aeb96c569e2ef8e443287f84f89069f304679487cc5ad"
          "P-384 field invert"
          (& curve.field))]
      [(ResidueErr _) (test.assert-true false "P-384 field invert")])
    (match (prime_curve.invert (& u) (& curve.order))
      [(ResidueOk inverse)
        (expect-residue
          inverse
          "2bd98b820ec8b5153a1dfe0d69cb6fda64b9a973ead2428e592ae524988a38416d1df9adfb789f63e33e6ffa14fbdbbd"
          "P-384 scalar invert"
          (& curve.order))]
      [(ResidueErr _) (test.assert-true false "P-384 scalar invert")])
    (expect-curve-point
      (prime_curve.point-double (& g) (& curve))
      "0408d999057ba3d2d969260045c55b97f089025959a6f434d651d207d19fb96e9e4fe0e86ebe0e64f85b96a9c75295df618e80f1fa5b1b3cedb7bfe8dffd6dba74b275d875bc6cc43e904e505f256ab4255ffd43e94d39e22d61501e700a940e80"
      "P-384 double G"
      (& curve))
    (expect-curve-point
      (prime_curve.point-add (& g) (& g) (& curve))
      "0408d999057ba3d2d969260045c55b97f089025959a6f434d651d207d19fb96e9e4fe0e86ebe0e64f85b96a9c75295df618e80f1fa5b1b3cedb7bfe8dffd6dba74b275d875bc6cc43e904e505f256ab4255ffd43e94d39e22d61501e700a940e80"
      "P-384 G + G"
      (& curve))
    (expect-curve-point
      (prime_curve.point-add
        (& g)
        (& (prime_curve.point-identity (& curve)))
        (& curve))
      "04aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab73617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5f"
      "P-384 G + O"
      (& curve))
    (expect-curve-point
      (prime_curve.public-double-mul (& u) (& v) (& q) (& curve))
      "04d01d4ceaa6bd146200742ecf073577ee5a53ed8298aff07fe65b55dbea2290957beabe88e6fb19e76a08ec3fca0d01cec7153aead4735b394c684ebe9c811bf6d986584539c58d598b99c99b54231f9c05abe04d9ece82645ff88ba442825027"
      "P-384 [u]G + [v]Q"
      (& curve))
    (expect-curve-point
      (prime_curve.public-double-mul
        (& n-minus-1)
        (& (zero-residue))
        (& q)
        (& curve))
      "04aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab7c9e821b569d9d390a26167406d6d23d6070be242d765eb831625ceec4a0f473ef59f4e30e2817e6285bce2846f15f1a0"
      "P-384 [n-1]G"
      (& curve))
    (test.assert-true
      (point-identity?
        (prime_curve.point-add
          (&
            (prime_curve.public-double-mul
              (& n-minus-1)
              (& (zero-residue))
              (& q)
              (& curve)))
          (& g)
          (& curve)))
      "P-384 [n]G = O")
    (expect-curve-point-error
      "04aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab73617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5e"
      5
      0
      "P-384 off-curve point"
      (& curve))
    (expect-curve-point-error
      "04fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffff3617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5f"
      2
      1
      "P-384 X = p"
      (& curve))
    (expect-curve-point-error
      "04aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffff"
      2
      49
      "P-384 Y = p"
      (& curve))
    (expect-curve-point-error
      "05aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab73617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5f"
      4
      0
      "P-384 wrong prefix"
      (& curve))
    (expect-curve-point-error
      "02aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab7"
      1
      49
      "P-384 compressed length"
      (& curve))))

(define (main) : i64
  (field-tests)
  (scalar-tests)
  (point-tests)
  (ecdsa-vector-test)
  (codec-tests)
  (p384-tests)
  42)