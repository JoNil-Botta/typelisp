;; #10291: `replace!` moves the inner `&mut` out of `*x` while `inner`
;; reborrows its referent.
(define (exercise [x : (&mut a (&mut r i64))] [n : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref (deref x)))]
    [old (replace! (deref x) n)]
    (set! (deref old) 7)
    (set! (deref inner) (+ (deref inner) 100))
    (deref inner)))

(define (main) : i64
  0)