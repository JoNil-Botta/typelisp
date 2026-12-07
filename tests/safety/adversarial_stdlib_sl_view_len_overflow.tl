;; #7063 adversarial stdlib: slice-view with len i64-max traps.
(define (main) : i64
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    (length (slice-view a 2 9223372036854775807))))