;; #9090: twin of callable_binder_struct_field_reference_field. The reference
;; field fixes the lifetime the function field shares.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) (& a i64))))

(define (ident [p : (& v i64)]) : (& v i64)
  p)

(defstruct Cell
  (:lifetimes a)
  (get (-> (& a i64) (& a i64)))
  (value (& a i64)))

(define (main) : i64
  (let
    [long : i64 1]
    [slot : (& long i64) (& long)]
    [cell (Cell ident (& long))]
    (let
      [short : i64 5]
      (set! slot (cell.get (& short))))
    (deref slot)))