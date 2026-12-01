;; #10291 accepted twin: `x` is stored through `out` after the last use of the
;; reborrow of the referent its `&mut` reaches. No caller can form the `out`
;; reference yet, so `exercise` is checked and compiled, not called.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))] [out : (&mut (&mut a (Holder r)))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [_set : unit (set! (deref inner) 41)]
    (set! (deref out) x)
    (set! (deref (deref out).slot) (+ (deref (deref out).slot) 1))
    (deref (deref out).slot)))

(define (main) : i64
  42)