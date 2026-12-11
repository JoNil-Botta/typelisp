;; #11250: an identity macro around an explicit dereference of a mutable
;; reference in a `let` initializer moves the referent out: rejected (E0208)
;; as the hand-written `(let [x (deref q)] 0)` is.
(import stdlib.string)

(defmacro (id [e : Expr]) : Expr
  e)

(defstruct Box2
  (v String))

(defstruct Pair
  (a Box2)
  (b i64))

(define (take [q : (&mut Pair)]) : i64
  (let
    [x (id (deref q))]
    0))

(define (main) : i64
  (let
    [pair (Pair (Box2 (string.copy "x")) 1)]
    (take (&mut pair))))