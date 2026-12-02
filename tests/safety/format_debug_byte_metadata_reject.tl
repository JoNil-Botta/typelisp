(import stdlib.format)

(define (render [metadata : (Tuple (Ptr u8) i64)]) : String
  (format.format "{:?}" metadata))