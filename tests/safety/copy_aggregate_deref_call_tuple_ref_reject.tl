;; A copy read through a computed reference of a tuple holding a borrow keeps
;; that borrow's lifetime.
(define (same [p : (& p (Tuple i64 (& a i64)))]) : (& p (Tuple i64 (& a i64)))
  p)

(define (main) : i64
  (let
    [outer : i64 1]
    [slot : (Tuple i64 (& outer i64)) (tuple 0 (& outer))]
    (let
      [inner : i64 41]
      [t : (Tuple i64 (& inner i64)) (tuple 1 (& inner))]
      ; Must fail: the copy holds a borrow of `inner`, which `slot` outlives.
      (set! slot (deref (same (& t)))))
    (deref (tuple-ref slot 1))))