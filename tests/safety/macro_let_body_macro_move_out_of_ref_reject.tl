;; #11250: a macro call anywhere in the body makes expansion type the enclosing
;; `let` bindings; a hand-written move out of a shared reference there is still
;; the move (E0208), not a region escape.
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
    [x p.a]
    (id 0)))

(define (main) : i64
  (let
    [pair (Pair (Box2 (string.copy "x")) 1)]
    (take (& pair))))