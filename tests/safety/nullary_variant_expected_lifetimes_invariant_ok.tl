;; #10275: a nullary variant of an enum invariant in `a` takes the annotation's
;; lifetime exactly, called or bare.
(defenum Slot
  (:lifetimes a)
  (Vacant)
  (Taken (&mut a (& a i64))))

(define (slot-value [s : (Slot x)]) : i64
  (match s
    [(Vacant) 0]
    [(Taken r) (deref (deref r))]))

(define (main) : i64
  (let
    [x : i64 1]
    [y : i64 2]
    [called : (Slot x) (Vacant)]
    [bare : (Slot y) Vacant]
    (+ (slot-value called) (slot-value bare))))