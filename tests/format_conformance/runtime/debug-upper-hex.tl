(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "{:X?}|{:#X?}|{:X?}|{:X?}|{:X?}|{:#08X?}\n"
        255
        255
        (cast -1 : i16)
        1.5
        'a'
        171))))