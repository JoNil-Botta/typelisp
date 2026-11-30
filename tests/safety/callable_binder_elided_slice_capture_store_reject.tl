;; #9098: a lambda's elided input lifetime inside a slice element is its own
;; too: the body cannot store the captured `p` into its slice parameter.
(define (put [b : (&mut hold (Slice (& r i64)))] [v : (& r i64)]) : unit
  (set! (array-ref b 0) v))

(define (poison [p : (& i64)] [cells : (&mut hold (Slice (& keep i64)))]) : unit
  ((lambda ([q : (&mut hold (Slice (& i64)))]) : unit
      (put q p))
    cells))

(define (main) : i64
  (let
    [long : i64 1]
    [cells : (Array (& long i64) 1) (array (& long))]
    (let
      [short : i64 2]
      (poison (& short) (&mut cells)))
    (deref (array-ref cells 0))))