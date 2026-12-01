;; #9090: twin of callable_binder_struct_field_return. The result type fixes
;; the struct lifetime to the argument's.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (make [_v : (& k i64)]) : (Ops k)
  (Ops ident))

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [ops (make (& long))]
    (let
      [short : i64 5]
      (set! slot (ops.get (& short))))
    (deref slot)))