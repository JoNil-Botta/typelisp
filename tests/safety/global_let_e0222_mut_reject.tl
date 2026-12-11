;; #8750: E0222 still rejects calling a global-mutating function while let-bound &mut is live.
(define counts : (Array i64 4)
  (array 0 0 0 0))

(define (clobber!) : unit
  (set! (array-ref counts 0) 9))

(define (main) : i64
  (let
    [r (&mut (array-ref counts 0))]
    (clobber!)
    (deref r)))