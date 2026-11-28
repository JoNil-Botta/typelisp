(import stdlib.sync as synchronization)

(defstruct PointerField
  (pointer (Ptr i64)))

(defenum Payload
  (Empty)
  (Items (Array PointerField 2)))

(import (synchronization.channel Payload) as queue)

(define (main) : i64
  0)