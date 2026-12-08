;; #7863 metamorphic macro corpus: one expression goes through two nested identity macros;
;; the program must be rejected (E0211) exactly like the hand-written form.
(defmacro (c200-idm [e : Expr]) : Expr
  e)

(defmacro (c200-idn [e : Expr]) : Expr
  `(c200-idm ,e))

(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (c200-idn (set! closed (+ closed fd))))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(define (main) : i64
  (let
    [h (Handle 5)]
    [flag : bool true]
    (when flag (close-handle h))
    closed))