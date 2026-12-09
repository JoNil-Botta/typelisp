;; Regression (#8890): inside `(let [a : i64 1] ...)`, a type annotation
;; `(Ptr (& a i64))` names the local binder `a`, not the shadowed caller
;; lifetime `a`, so storing it into `b.ptr : (Ptr (& caller_a i64))` is
;; rejected.
(defstruct PtrBox
  (:lifetimes a)
  (ptr (Ptr (& a i64))))

(define (store [b : (&mut a (PtrBox a))]) : unit
  (let
    [a : i64 1]
    [q : (Ptr (& a i64)) (ptr-null : (Ptr (& a i64)))]
    (set! b.ptr q)))

(define (main) : i64
  0)