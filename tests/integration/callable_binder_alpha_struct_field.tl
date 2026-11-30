;; #9090: a struct field's function type owns `a`. A function spelled `v`
;; converts to it, and the struct value holds nothing of either lifetime.
(defstruct Ops
  (get (-> (& a i64) i64)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (make) : Ops
  (Ops read-it))

(define (main) : i64
  (let
    [ops (Ops read-it)]
    [get ops.get]
    [other (make)]
    [again other.get]
    [one : i64 20]
    [two : i64 22]
    (+ (get (& one)) (again (& two)))))