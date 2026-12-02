;; A field of `(deref x)`, where `x` is a reference to a reference, is
;; borrowed through both references, as a read or a store of it already is.
;; No caller can form a reference to a reference to a holder yet, so these
;; are checked, not run.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (bump [x : (&mut s (&mut t (Holder r)))]) : (&mut s i64)
  (let
    [inner (&mut (deref (deref x).slot))]
    (set! (deref inner) (+ (deref inner) 1))
    (&mut (deref (deref x).slot))))

(define (field [x : (&mut s (&mut t (Holder r)))]) : i64
  (let
    [slot (&mut (deref x).slot)]
    (set! (deref slot) 41)
    (deref (deref x).slot)))

(define (peek [x : (& s (& t (Holder r)))]) : i64
  (let
    [v (& (deref (deref x).slot))]
    (deref v)))

(define (main) : i64
  42)