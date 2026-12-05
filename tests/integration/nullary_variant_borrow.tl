(defenum S
  (Empty)
  (Full i64))

(defstruct Fields
  (Empty S))

(define (value [s : (& S)]) : i64
  (match s
    [Empty 7]
    [(Full x) x]))

(define (tail) : i64
  (value (& S.Empty)))

(define (keep [s : (& S)]) : (& S)
  s)

(define (shadow [Empty : S]) : i64
  (value (keep (& Empty))))

(define (project [S : Fields]) : i64
  (value (keep (& S.Empty))))

(define (write [s : (&mut S)]) : i64
  (set! (deref s) (Full 5))
  (value s))

(define (main) : i64
  (+
    (value (& Empty))
    (tail)
    (shadow (Full 11))
    (project (Fields (Full 12)))
    (write (&mut Empty))))