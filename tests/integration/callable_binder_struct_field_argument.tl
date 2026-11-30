;; #9090: a constructor argument that has not chosen its struct lifetime does
;; not choose the callee's: the reference argument does, whichever comes first,
;; and the constructor is then checked against the chosen parameter type.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (run [ops : (Ops k)] [v : (& k i64)]) : i64
  (ops.get v))

(define (run-rev [v : (& k i64)] [ops : (Ops k)]) : i64
  (ops.get v))

(define (main) : i64
  (let
    [one : i64 20]
    [two : i64 22]
    (+ (run (Ops read-it) (& one)) (run-rev (& two) (Ops read-it)))))