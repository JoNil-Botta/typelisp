;; #10291 accepted twin: `replace!` moves the old `*x`, and then the old
;; field, out after the last use of the reborrow of the slot's referent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise
  [x : (&mut a (Holder r))]
  [n : (&mut r i64)]
  [m : (&mut r i64)]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [_set : unit (set! (deref inner) 30)]
    [old (replace! (deref x) (Holder n))]
    [_old : unit (set! (deref old.slot) (+ (deref old.slot) 10))]
    [seen : i64 (deref old.slot)]
    [again (&mut (deref x.slot))]
    [_again : unit (set! (deref again) 1)]
    [field (replace! x.slot m)]
    (set! (deref field) (+ (deref field) 1))
    (+ seen (deref field))))

(define (wrap [p : (&mut r i64)] [q : (&mut r i64)] [s : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise (&mut h) q s)))

(define (main) : i64
  (let
    [first : i64 0]
    [second : i64 0]
    [third : i64 0]
    (wrap (&mut first) (&mut second) (&mut third))))