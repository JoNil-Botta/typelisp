;; #8750: E0207 still rejects aliasing &mut and & of a global array element.
(define counts : (Array i64 4)
  (array 0 0 0 0))

(define (main) : i64
  (let
    [r1 (&mut (array-ref counts 0))]
    [r2 (& (array-ref counts 0))]
    (+ (deref r1) (deref r2))))