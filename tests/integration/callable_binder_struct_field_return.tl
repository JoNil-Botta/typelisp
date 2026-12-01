;; #9090: the declared result type chooses the struct lifetime that no
;; argument of `(Ops read-it)` constrains.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (make [_v : (& k i64)]) : (Ops k)
  (Ops read-it))

(define (main) : i64
  (let
    [one : i64 20]
    [two : i64 22]
    [first (make (& one))]
    [second (make (& two))]
    (+ (first.get (& one)) (second.get (& two)))))