;; #9090: as callable_binder_struct_field_nested_only, for an enum variant
;; whose only payload is the constructor.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(defenum MaybeOps
  (:lifetimes a)
  (Has (Ops a))
  (Empty))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(define (main) : i64
  (let
    [long : i64 42]
    [m : (MaybeOps long) (MaybeOps.Has (Ops ident))]
    (match m
      [(Has ops) (deref (ops.get (& long)))]
      [(Empty) 0])))