;; #7063 adversarial stdlib: utf8 validate rejects overlong, surrogate, >U+10FFFF, stray continuation and truncated input.
(import stdlib.string_utf8 as utf8)
(import stdlib.byte_buf)

(define (mk [bs : (& (Slice i64))]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    (let
      [i : i64 0]
      (while (< i (length bs))
        (set! buf (byte_buf.push buf (cast (array-ref bs i) : u8)))
        (set! i (+ i 1))))
    (byte_buf.to-string buf)))

(define (bad? [s : String]) : i64
  (match (utf8.validate (& s))
    [(utf8.ValidationResult.Valid) 0]
    [(utf8.ValidationResult.Invalid _) 1]))

(define (main) : i64
  (let
    [a1 : (Array i64 2) (array 0xc0 0x80)]
    [a2 : (Array i64 3) (array 0xed 0xa0 0x80)]
    [a3 : (Array i64 4) (array 0xf5 0x80 0x80 0x80)]
    [a4 : (Array i64 1) (array 0x80)]
    [a5 : (Array i64 3) (array 0xe2 0x28 0xa1)]
    [a6 : (Array i64 2) (array 0xf0 0x9f)]
    [a7 : (Array i64 1) (array 0xff)]
    [a8 : (Array i64 4) (array 0xf4 0x90 0x80 0x80)]
    (+
      34
      (bad? (mk (& a1)))
      (bad? (mk (& a2)))
      (bad? (mk (& a3)))
      (bad? (mk (& a4)))
      (bad? (mk (& a5)))
      (bad? (mk (& a6)))
      (bad? (mk (& a7)))
      (bad? (mk (& a8))))))