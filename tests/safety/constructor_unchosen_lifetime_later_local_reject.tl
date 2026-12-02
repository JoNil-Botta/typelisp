;; #10274: twin of constructor_unchosen_lifetime_innermost. The unannotated
;; binding fixes `a` once, to `x`, the innermost lifetime at the binding; a
;; local declared later is shorter-lived and cannot go through the field.
(defstruct Ops
  (:lifetimes a)
  (get (-> (& a i64) i64)))

(define (read-it [p : (& v i64)]) : i64
  (deref p))

(define (main) : i64
  (let
    [x : i64 42]
    [ops (Ops read-it)]
    (let
      [y : i64 1]
      (ops.get (& y)))))