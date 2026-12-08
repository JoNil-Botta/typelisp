;; #11045: a `(comptime ...)` fold whose `while` never ends stops with the CTFE
;; fuel diagnostic, located at the fold, instead of hanging the compiler.
(define (main) : i64
  (comptime
    (let
      [n : i64 0]
      (while true
        (set! n (+ n 1)))
      n)))
