;; A user macro named unsafe does not create an unsafe context.
(defmacro (unsafe
  [e : Expr]) : Expr
  e)

(define (main) : i64
  (let
    [x : i64 3]
    (ptr-read (ptr-addr-of x))))