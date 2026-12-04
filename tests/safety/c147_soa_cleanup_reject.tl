(import stdlib.soa)

(define (release-fd [_fd : i32]) : unit
  unit)

(defstruct Handle
  (:cleanup close-handle)
  (fd i32 (:cleanup release-fd)))

(import (soa.soa Handle) as handle_soa)

(define (main) : i64
  0)