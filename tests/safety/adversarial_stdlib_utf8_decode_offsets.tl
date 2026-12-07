;; #7063 adversarial stdlib: utf8 decode-at at -1, end, end+1, i64-max and mid-scalar.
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

(define (main) : i64
  (let
    [a : (Array i64 7) (array 0x61 0xc3 0xa9 0xf0 0x9f 0x98 0x80)]
    [s : String (mk (& a))]
    [r1 : i64
      (match (utf8.decode-at (& s) -1)
        [(utf8.DecodeResult.Error e) 10]
        [_ 0])]
    [r2 : i64
      (match (utf8.decode-at (& s) 7)
        [(utf8.DecodeResult.End) 10]
        [_ 0])]
    [r3 : i64
      (match (utf8.decode-at (& s) 8)
        [(utf8.DecodeResult.Error e) 10]
        [_ 0])]
    [r4 : i64
      (match (utf8.decode-at (& s) 9223372036854775807)
        [(utf8.DecodeResult.Error e) 6]
        [_ 0])]
    [r5 : i64
      (match (utf8.decode-at (& s) 2)
        [(utf8.DecodeResult.Error e) 6]
        [_ 0])]
    (+ r1 r2 r3 r4 r5)))