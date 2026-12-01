(import stdlib.byte_buf)
(import stdlib.format)
(import stdlib.io)

(define (emit [value : (& str)]) : unit
  (io.stdout-write (byte_buf.str-as-bytes value)))

(define (main) : unit
  (let
    [value : String (format.format "{}" "held")]
    [inner (format.args "inner={:>6}" value)]
    [outer (format.args "[{:X?}]" inner)]
    (emit (& (format.format outer)))
    (emit (& (format.format outer)))))