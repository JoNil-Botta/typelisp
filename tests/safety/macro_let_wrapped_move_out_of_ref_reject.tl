;; #11250: an identity macro around a move out of a shared reference in a
;; `let` initializer is the move it wraps: rejected (E0208) exactly like the
;; hand-written `(let [x p.a] 0)`, not reported as a region escape.
(import stdlib.string)

(defmacro (id [e : Expr]) : Expr
  e)

(defstruct Box2
  (v String))

(defstruct Pair
  (a Box2)
  (b i64))

(define (take [p : (& Pair)]) : i64
  (let
    [x (id p.a)]
    0))

(define (main) : i64
  (let
    [pair (Pair (Box2 (string.copy "x")) 1)]
    (take (& pair))))