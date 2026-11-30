;; #9098: a function type owns `outer`, so an argument fixed to `program` there
;; is rejected. A closure in the callee forwards its argument through the
;; callback, and its call keeps the argument apart from what it captures; with
;; `id-prog` accepted, a reference to the local `x` would return as `program`.
(define (id-prog [q : (& program i64)]) : (& program i64)
  q)

(define (leak [cb : (-> (& outer i64) (& program i64))]) : (& program i64)
  (let
    [g
      (lambda ([q : (& i64)]) : (& program i64)
        (cb q))]
    [x : i64 7]
    (g (& x))))

(define (main) : i64
  (deref (leak id-prog)))