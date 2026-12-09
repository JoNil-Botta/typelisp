;; #9051: explicit-deref array projection through a &mut-returning call works
;; in replace! and updates the original storage.
(define (locate [value : (&mut value (Array i64 2))]) : (&mut
    value
    (Array i64 2))
  value)

(define (main) : i64
  (let
    [value : (Array i64 2) (array 41 9)]
    [old (replace! (array-ref (deref (locate (&mut value))) 0) 42)]
    (if (and (= old 41) (= (array-ref value 0) 42) (= (array-ref value 1) 9))
      42
      1)))