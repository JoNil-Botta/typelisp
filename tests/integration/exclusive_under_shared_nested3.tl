;; #10326: exclusive accesses through `***x` reach the path through `**x`
;; while nothing borrows it. No caller can form a mutable reference to a
;; mutable reference yet, so `exercise` is checked and compiled, not called.
(define (exercise [x : (&mut a (&mut b (&mut c i64)))]) : i64
  (let
    [inner (&mut (deref (deref (deref x))))]
    (set! (deref inner) 41)
    (set! (deref (deref (deref x))) (+ (deref (deref (deref x))) 1))
    (deref (deref (deref x)))))

(define (main) : i64
  42)