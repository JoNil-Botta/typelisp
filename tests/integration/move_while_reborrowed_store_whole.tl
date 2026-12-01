;; #10291 accepted twin: a store through `x` writes `*x` and reaches nothing
;; through the `&mut` it replaces, so the reborrow of the old slot's referent
;; stays usable (Rust accepts the same assignment).
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))] [n : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [_store : unit (set! (deref x) (Holder n))]
    [_set : unit (set! (deref inner) 40)]
    [seen : i64 (deref inner)]
    (set! (deref x.slot) 2)
    (+ seen (deref x.slot))))

(define (wrap [p : (&mut r i64)] [q : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise (&mut h) q)))

(define (main) : i64
  (let
    [first : i64 0]
    [second : i64 0]
    (wrap (&mut first) (&mut second))))