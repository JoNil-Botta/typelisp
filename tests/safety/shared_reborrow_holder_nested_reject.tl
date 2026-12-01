;; #10300: a shared reborrow of `*x` reads the referent behind the inner
;; `&mut`, which `inner` still reborrows exclusively.
(define (peek [h : (& a (&mut r i64))]) : i64
  (deref (deref h)))

(define (exercise [x : (&mut a (&mut r i64))]) : i64
  (let
    [inner (&mut (deref (deref x)))]
    [seen (peek x)]
    (set! (deref inner) 7)
    seen))

(define (main) : i64
  0)