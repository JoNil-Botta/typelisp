;; #9090: twin of callable_binder_struct_field_annotated for `set!`: the
;; place's type fixes the struct lifetime of the value written to it.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (first [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [ops : (Ops long) (Ops first)]
    (let
      [short : i64 5]
      (set!
        slot
        (begin
          (set! ops (Ops ident))
          (ops.get (& short)))))
    (deref slot)))