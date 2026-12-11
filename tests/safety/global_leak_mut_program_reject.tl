;; #8750 soundness guard (b): returning &mut of a global as (&mut program T) must fail.
(define counts : (Array i64 4)
  (array 0 0 0 0))

(define (leak-mut) : (&mut program i64)
  (&mut (array-ref counts 0)))

(define (main) : i64
  0)