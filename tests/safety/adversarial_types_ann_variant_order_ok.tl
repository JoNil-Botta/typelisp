;; A bare variant under `ann` builds the annotated enum's variant, not the first enum declaring the name.
(defenum C
  (A)
  (B))

(defenum D
  (B)
  (A))

(define (main) : i64
  (match (ann B : D)
    [A 1]
    [B 2]))