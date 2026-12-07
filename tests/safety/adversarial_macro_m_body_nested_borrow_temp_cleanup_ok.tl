;; #7863 metamorphic macro corpus: the body comes from a macro whose expansion calls a second macro (nested expansion);
;; the program must be accepted.
(defmacro (c200-gen1) : Expr
  `(begin
    (let
      [a (read-fd (& (Handle 10)))]
      [b (read-fd (& (Handle 20)))]
      (+ a b closed))))

(defmacro (c200-gen2) : Expr
  `(c200-idm (c200-gen1)))

(defmacro (c200-idm [e : Expr]) : Expr
  e)

(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(define (read-fd [h : (& Handle)]) : i64
  h.fd)

(define (main) : i64
  (c200-gen2))