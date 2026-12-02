(import stdlib.byte_buf as bb)
(import stdlib.format as fmt)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (bb.str-as-bytes value)))

(define (main) : i64
  (let
    [buf
      (bb.push
        (bb.push (bb.push (bb.with-capacity 64) (cast 0 : u8)) (cast 9 : u8))
        (cast 255 : u8))]
    (emit (& (fmt.format "{0:?}|{0:#?}|{0:x?}|{0:X?}|{0:#X?}\n" buf)))
    (let
      [shared (bb.bytes-slice-view (bb.as-bytes buf) 1 2)]
      (emit (& (fmt.format "{0:?}|{0:#?}|{0:x?}|{0:X?}\n" shared))))
    (let
      [mutable (bb.bytes-mut-slice-view (bb.as-mut-bytes (&mut buf)) 0 2)]
      (emit (& (fmt.format "{0:?}|{0:#?}|{0:x?}|{0:X?}\n" mutable))))
    0))