;; #10274: with no lifetime in scope at the binding, nothing can fix the
;; struct's lifetime; the diagnostic names it and asks for an annotation.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (main) : i64
  (let
    [ops (Ops read-it)]
    0))