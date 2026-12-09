;; #9051 / #8897: replace! through a call returning a mutable borrow of a
;; by-value scalar local preserves #8897's located E0207 diagnostic.
(define (locate [value : (&mut value i64)]) : (&mut value i64)
  value)

(define (main) : i64
  (let
    [value : i64 41]
    [old (replace! (deref (locate (&mut value))) 42)]
    (if (and (= old 41) (= value 42))
      42
      1)))