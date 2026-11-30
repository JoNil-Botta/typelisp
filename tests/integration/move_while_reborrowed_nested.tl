;; #10291 accepted twin: the outer reference moves after the last use of the
;; reborrow of the inner referent. No caller can form a mutable reference to a
;; mutable reference yet, so `exercise` is checked and compiled, not called.
(define (exercise [x : (&mut a (&mut b i64))]) : i64
  (let
    [inner (&mut (deref (deref x)))]
    [_set : unit (set! (deref inner) 40)]
    [alias x]
    (set! (deref (deref alias)) (+ (deref (deref alias)) 2))
    (deref (deref alias))))

(define (main) : i64
  42)