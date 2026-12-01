;; #10300: reading the holder and its referent while no exclusive reborrow of
;; the referent is live.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (peek [h : (& a (Holder r))]) : i64
  (deref h.slot))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [seen (peek x)]
    [inner (&mut (deref x.slot))]
    (set! (deref inner) (+ seen 1))
    (+ (deref x.slot) (peek x) -40)))

(define (wrap [p : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise (&mut h))))

(define (main) : i64
  (let
    [value : i64 40]
    (wrap (&mut value))))