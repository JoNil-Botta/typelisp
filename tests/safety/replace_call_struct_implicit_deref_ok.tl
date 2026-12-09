;; #9051: `replace!` through a struct field projected from a `&mut`-returning
;; call preserves the storage place and runs cleanly.
(defstruct Pair
  (left i64)
  (right i64))

(define (get-pair [p : (&mut r Pair)]) : (&mut r Pair)
  p)

(define (main) : i64
  (let
    [p : (Box Pair) (box (Pair 10 30))]
    [old : i64 (replace! (get-pair (&mut (deref p))).left 32)]
    (+ old (deref p).left)))