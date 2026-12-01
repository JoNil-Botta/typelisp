;; #10300: passing the `&mut` holder to a shared parameter reborrows `*x`
;; shared, a read of the referent behind `x.slot`, while `inner` still
;; reborrows that referent exclusively.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (peek [h : (& a (Holder r))]) : i64
  (deref h.slot))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [seen (peek x)]
    (set! (deref inner) 7)
    seen))

(define (main) : i64
  0)