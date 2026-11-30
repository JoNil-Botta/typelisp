;; #9090: as callable_binder_struct_field_nested, with the nested constructor
;; as the only argument: the annotation chooses for both constructors.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(defstruct Pack1
  (:lifetimes a)
  (ops (Ops a)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (main) : i64
  (let
    [long : i64 42]
    [pack : (Pack1 long) (Pack1 (Ops read-it))]
    (pack.ops.get (& long))))