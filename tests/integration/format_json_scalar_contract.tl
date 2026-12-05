(import stdlib.format)
(import stdlib.json)
(import stdlib.string)

(define (limbs-ok?) : bool
  (let
    [value (format.bn-from-u64-cap 0x8000000000000000 3)]
    [only-low (format.bn-from-u64-cap (cast 1 : u64) 3)]
    (unless (= (format.bn-norm-len (& value.limbs) 3) 2) (return false))
    (unless (= (format.bn-norm-len (& only-low.limbs) 0) 0) (return false))
    (unless (format.bn-bit-set? (& value) 63) (return false))
    (when (format.bn-bit-set? (& value) 64) (return false))
    (when (format.bn-bit-set? (& value) -1) (return false))
    (when (format.bn-low-bits-nonzero? (& value) 63) (return false))
    (unless (format.bn-low-bits-nonzero? (& value) 64) (return false))
    (unless
      (format.bn-low-bits-nonzero? (& only-low) 9223372036854775807)
      (return false))
    true))

(define (main) : i64
  (unless (limbs-ok?) (return 25))
  (let
    [code : i64 0]
    [digits "0123456789abcdef"]
    (while (< code 256)
      (let
        [c (cast code : char)]
        [decimal (and (>= code 48) (< code 58))]
        [upper (and (>= code 65) (< code 71))]
        [lower (and (>= code 97) (< code 103))]
        [whitespace (or (= code 32) (= code 9) (= code 13) (= code 10))]
        (unless (= (json.char-code c) code) (return 1))
        (unless (= (json.digit-code? code) decimal) (return 2))
        (unless (= (json.space-code? code) whitespace) (return 3))
        (unless
          (= (json.number-exponent-code? code) (or (= code 69) (= code 101)))
          (return 4))
        (when
          decimal
          (unless (= (json.number-digit-value c) (- code 48)) (return 5)))
        (if (or decimal upper lower)
          (let
            [n (json.hex-value c)]
            [expected
              (-
                code
                (if decimal
                  48
                  (if upper
                    55
                    87)))]
            (unless (= n expected) (return 6))
            (unless
              (=
                (format.format-debug-hex-digit n)
                (cast (string-ref digits expected) : u8))
              (return 7)))
          (unless (= (json.hex-value c) -1) (return 8))))
      (+= code 1))
    (unless (= (json.char-code (cast 255 : char)) 255) (return 9))
    (when (json.digit-code? -1) (return 10))
    (when (json.space-code? 11) (return 11))
    (when (json.number-exponent-code? 102) (return 12))
    (unless (= (json.number-digit-value (cast 57 : char)) 9) (return 13))
    (unless (= (format.format-debug-hex-digit 15) (cast 102 : u8)) (return 14))
    (let
      [largest : u64 (cast -1 : u64)]
      [zero : u64 (cast 0 : u64)]
      (unless (= (format.format-u64-digit-count largest) 20) (return 15))
      (unless (= (format.format-u64-digit-count zero) 1) (return 16))
      (unless
        (= (format.format-u64-radix-digit-count largest 1) 64)
        (return 17))
      (unless
        (= (format.format-u64-radix-digit-count largest 3) 22)
        (return 18))
      (unless
        (= (format.format-u64-radix-digit-count largest 4) 16)
        (return 19))
      (unless (= (format.format-u64-radix-digit-count zero 4) 1) (return 20))
      (unless (= (format.ftoa-msb-index largest) 63) (return 21))
      (unless (= (format.ftoa-msb-index zero) 0) (return 22))
      (unless
        (string.eq (format.format-pointer-core largest) "0xffffffffffffffff")
        (return 23))
      (unless (string.eq (format.format-pointer-core zero) "0x0") (return 24))))
  42)