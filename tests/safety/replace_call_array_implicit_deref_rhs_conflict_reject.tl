;; #9051: implicit-deref replace! through a &mut-returning call still rejects
;; RHS mutation of the borrowed array.
(define (locate [value : (&mut value (Array i64 2))]) : (&mut
    value
    (Array i64 2))
  value)

(define (main) : i64
  (let
    [value : (Array i64 2) (array 41 9)]
    [old
      (replace!
        (array-ref (locate (&mut value)) 0)
        (begin
          (set! (array-ref value 0) 7)
          42))]
    old))