;; #9051: `replace!` through a tuple element projected from a `&mut`-returning
;; call preserves the storage place and runs cleanly.
(define (get-tup [t : (&mut r (Tuple i64 i64))]) : (&mut r (Tuple i64 i64))
  t)

(define (main) : i64
  (let
    [t : (Box (Tuple i64 i64)) (box (tuple 10 30))]
    [old : i64 (replace! (tuple-ref (get-tup (&mut (deref t))) 0) 32)]
    (+ old (tuple-ref (deref t) 0))))