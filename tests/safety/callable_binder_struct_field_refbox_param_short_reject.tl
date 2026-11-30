;; #9090: twin of callable_binder_struct_field_refbox_param. The annotation
;; fixes the lifetime of the struct the field's function takes and returns.
(defstruct RefBox
  (:lifetimes a)
  (value (& a i64)))

(defstruct Pick
  (:lifetimes a)
  (f (-> (RefBox a) (& a i64))))

(define (inner [b : (RefBox q)]) : (& q i64)
  b.value)

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [pick : (Pick long) (Pick inner)]
    (let
      [short : i64 5]
      (set! slot (pick.f (RefBox (& short)))))
    (deref slot)))