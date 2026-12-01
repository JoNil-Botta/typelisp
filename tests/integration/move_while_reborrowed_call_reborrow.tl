;; #10291 accepted twin: `x` is reborrowed for a call after the last use of
;; the reborrow of the referent its `&mut` reaches, and two-phase: an argument
;; may still read a shared reborrow of that referent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (poke [h : (&mut a (Holder r))] [n : i64]) : unit
  (set! (deref h.slot) (+ (deref h.slot) n)))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [_set : unit (set! (deref inner) 20)]
    [_first : unit (poke x 1)]
    [seen (& (deref x.slot))]
    (poke x (deref seen))
    (deref x.slot)))

(define (wrap [x : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder x)]
    (exercise (&mut h))))

(define (main) : i64
  (let
    [value : i64 0]
    (wrap (&mut value))))