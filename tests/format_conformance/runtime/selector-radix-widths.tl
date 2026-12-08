(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "{:x}|{:x}|{:b}|{:o}|{:X}|{:b}|{:o}\n"
        -1
        (cast -1 : i64)
        (cast -2 : i8)
        (cast -8 : i16)
        (cast 4294967295 : u32)
        (cast 0 : u64)
        (cast 18446744073709551615 : u64)))))