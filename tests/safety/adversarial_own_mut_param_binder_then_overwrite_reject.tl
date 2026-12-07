;; A payload binder through a &mut parameter blocks overwriting the enum.
(import stdlib.string)

(defenum E
  (A String)
  (B))

(define (f [e : (&mut E)]) : i64
  (match (& (deref e))
    [(A s)
      (set! (deref e) (B))
      (string.string-length s)]
    [(B) 0]))

(define (main) : i64
  (let
    [e : E (A (string.int->string 12345))]
    (f (&mut e))))