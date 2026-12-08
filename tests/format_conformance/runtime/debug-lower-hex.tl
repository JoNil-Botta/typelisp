(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (emit
    (&
      (format.format
        "{:x?}|{:#x?}|{:x?}|{:x?}|{:x?}|{:08x?}\n"
        255
        255
        (cast -1 : i8)
        1.5
        "AB"
        171))))