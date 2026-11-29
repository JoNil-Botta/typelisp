;; lint-allow: function-name-case -- same spelling as the stdlib intrinsic.
(define (tl_str_from_parts [a : i64] [b : i64] [c : i64]) : i64
  (+ a (+ b c)))

(define (main) : i64
  (tl_str_from_parts 9 13 20))