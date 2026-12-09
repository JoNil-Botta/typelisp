;; A transformer body runs before expansion reaches the `late` import, so the
;; layout of `Holder`, whose field names `late.Vec`, is not known yet: the
;; query reports it at the type instead of guessing a word for the field
;; (#11054, #11055).
(import stdlib.comptime)
(import stdlib.vector)

(defstruct Holder
  (pre u8)
  (f late.Vec)
  (post u8))

(defmacro (holder-size) : i64
  (comptime.expr-int (size-of (type Holder))))

(define (main) : i64
  (holder-size))

(import (vector.vector i64 core) as late)