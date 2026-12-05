(defenum S
  (empty)
  (Full i64))

(defstruct Fields
  (empty S))

(define (value [s : (& S)]) : i64
  (match s
    [empty 7]
    [(Full x) x]))

(define (tail) : i64
  (value (& S.empty)))

(define (keep [s : (& S)]) : (& S)
  s)

(define (shadow [empty : S]) : i64
  (value (keep (& empty))))

(define (project [fields : Fields]) : i64
  (value (keep (& fields.empty))))

(define (write [s : (&mut S)]) : i64
  (set! (deref s) (Full 5))
  (value s))

(define (main) : i64
  (+
    (value (& empty))
    (tail)
    (shadow (Full 11))
    (project (Fields (Full 12)))
    (write (&mut empty))))