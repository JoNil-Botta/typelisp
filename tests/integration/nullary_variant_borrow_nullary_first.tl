(defenum A
  (full i64)
  (empty))

(defenum B
  (empty i64)
  (other))

(define (read [s : (& A)]) : i64
  (match s
    [A.empty 7]
    [(A.full n) n]))

(define (bare-tail) : i64
  (read (& empty)))

(define (annotated-tail) : i64
  (read (& (ann empty : A))))

(define (read-mut [s : (&mut A)]) : i64
  (set! (deref s) (A.full 9))
  (read s))

(define (keep [s : (& A)]) : (& A)
  s)

(define (shadow [empty : A]) : i64
  (read (keep (& empty))))

(define (main) : i64
  (+
    (read (& empty))
    (read (& (ann empty : A)))
    (bare-tail)
    (annotated-tail)
    (read-mut (&mut empty))
    (shadow (A.full 5))))