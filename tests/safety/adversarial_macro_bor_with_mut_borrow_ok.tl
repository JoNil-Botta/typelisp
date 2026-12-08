;; #7863 metamorphic macro corpus: a borrow is built by `comptime.expr-borrow` / `comptime.expr-mut-borrow`;
;; the program must be accepted.
(import stdlib.comptime)

(defmacro (c200-mbor [p : Expr]) : Expr
  (comptime.expr-mut-borrow p))

(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(define (bump [h : (&mut Handle)]) : unit
  (set! h.fd (+ h.fd 3)))

(define (main) : i64
  (with ([h (Handle 5) close-handle]) (bump (c200-mbor h)) (bump (&mut h)))
  closed)