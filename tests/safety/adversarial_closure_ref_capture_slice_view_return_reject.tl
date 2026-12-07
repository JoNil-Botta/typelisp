;; A captured Slice view of a local array escapes with the closure.
(define (mk) : (-> i64)
  (let
    [a : (Array i64 2) (array 42 1)]
    [s : (& a (Slice i64)) (slice-view a 0 2)]
    (lambda () : i64
      (array-ref s 0))))

(define (main) : i64
  ((mk)))