(defenum B
  (empty i64)
  (other))

(defenum A
  (full i64)
  (empty))

(define (keep [s : (& A)]) : (& A)
  s)

(define (main) : i64
  (match (keep (& (ann empty : A)))
    [A.empty 42]
    [_ 1]))