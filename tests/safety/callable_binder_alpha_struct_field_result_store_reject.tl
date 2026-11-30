;; #9090: twin of callable_binder_alpha_struct_field, storing the result of a
;; call through the field with a short borrow.
(defstruct Ops
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [ops (Ops ident)]
    [get ops.get]
    (let
      [short : i64 5]
      (set! slot (get (& short))))
    (deref slot)))