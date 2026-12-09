;; #8890: borrowing a self-named nominal carrier's own stack slot must not
;; claim its caller lifetime `a`.
(defstruct Holder
  (:lifetimes a)
  (val i64)
  (cb (-> (& a i64) unit)))

(define (leak [a : (Holder a)]) : unit
  (let
    [sink a.cb]
    (sink (& a.val))))

(define (main) : i64
  0)