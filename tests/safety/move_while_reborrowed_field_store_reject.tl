;; #10291: storing the parameter in a field moves it; the reborrow of its
;; referent is still read afterwards.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut r i64)] [h : (&mut (Holder r))]) : i64
  (let
    [inner (&mut (deref x))]
    (set! h.slot x)
    (set! (deref h.slot) 7)
    (deref inner)))

(define (main) : i64
  0)