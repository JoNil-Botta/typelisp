;; #11143 negative control: genuinely mismatched `(Box i32)` inside `with` is rejected for `(Box i64)`.
(define (cleanup-id [_x : i64]) : unit
  unit)

(define (main) : i64
  (let
    [t : (Box i64) (with ([x 0 cleanup-id]) (box (ann -1 : i32)))]
    (deref t)))