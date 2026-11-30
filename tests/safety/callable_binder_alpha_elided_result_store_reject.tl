;; #9090: twin of callable_binder_alpha_elided_annotation, storing the result
;; of a call with a short borrow.
(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [get : (-> (& i64) (& i64))
      (lambda ([q : (& i64)]) : (& i64)
        q)]
    (let
      [short : i64 5]
      (set! slot (get (& short))))
    (deref slot)))