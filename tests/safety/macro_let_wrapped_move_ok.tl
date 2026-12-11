;; #11250: identity-macro-wrapped `let` initializers that are valid by hand stay
;; valid: a move out of an owned parameter, a Copy field read through a
;; reference, and a borrow of a local's field.
(import stdlib.string)

(defmacro (id [e : Expr]) : Expr
  e)

(defstruct Box2
  (v String))

(defstruct Pair
  (a Box2)
  (b i64))

(define (eat [b : Box2]) : i64
  (string.string-length (& b.v)))

(define (own [p : Pair]) : i64
  (let
    [x (id p.a)]
    (eat x)))

(define (copy-out [p : (& Pair)]) : i64
  (let
    [n (id p.b)]
    (+ n (id p.b))))

(define (lend [p : (& Pair)]) : i64
  (let
    [local (Pair (Box2 (string.copy "abcd")) 3)]
    (let
      [r (id (& local.a))]
      (+ (string.string-length (& r.v)) p.b))))

(define (main) : i64
  (let
    [q (Pair (Box2 (string.copy "xy")) 5)]
    (+ (copy-out (& q)) (lend (& q)) (own q))))