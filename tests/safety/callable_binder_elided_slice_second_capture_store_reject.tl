;; #9098: as callable_binder_elided_slice_capture_store_reject, where the
;; slice element is the lambda's second elided lifetime and `p` the enclosing
;; signature's second.
(define (put [b : (&mut hold (Slice (& r i64)))] [v : (& r i64)]) : unit
  (set! (array-ref b 0) v))

(define (poison
  [a : (& i64)]
  [p : (& i64)]
  [cells : (&mut hold (Slice (& keep i64)))]) : unit
  ((lambda ([q : (&mut (Slice (& i64)))]) : unit
      (put q p))
    cells))

(define (main) : i64
  (let
    [one : i64 1]
    [long : i64 1]
    [cells : (Array (& long i64) 1) (array (& long))]
    (let
      [short : i64 2]
      (poison (& one) (& short) (&mut cells)))
    (deref (array-ref cells 0))))