;; Three-level nested variant patterns covering every combination are exhaustive and pick the right arm.
(defenum A
  (A1)
  (A2))

(defenum B
  (B1 A)
  (B2 A))

(defenum C
  (C1 B))

(define (f [c : C]) : i64
  (match c
    [(C1 (B1 (A1))) 1]
    [(C1 (B1 (A2))) 2]
    [(C1 (B2 (A1))) 3]
    [(C1 (B2 (A2))) 4]))

(define (main) : i64
  (+
    (+ (f (C1 (B1 A1))) (f (C1 (B1 A2))))
    (+ (f (C1 (B2 A1))) (f (C1 (B2 A2))))))