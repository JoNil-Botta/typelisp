;; #9090: as callable_binder_alpha_fixed_as_elided_reject, for a struct field
;; whose function type owns `a`.
(defstruct Ops
  (get (-> (& a i64) i64)))

(define (read [p : (& keep i64)]) : i64
  (let
    [ops
      (Ops
        (lambda ([q : (& keep i64)]) : i64
          (deref q)))]
    0))

(define (main) : i64
  0)