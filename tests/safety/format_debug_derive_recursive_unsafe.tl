(import stdlib.debug)
(import stdlib.format)

(defenum Left
  (End)
  (Next (Box Right)))

(defenum Right
  (Back (Box Left))
  (PtrVal (Ptr i64)))

(import (stdlib.debug.derive Left) as registered)

(define (main) : i64
  (let
    [v : Left Left.End]
    (format.format "{:?}" v))
  42)