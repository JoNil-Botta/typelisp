;; #8890: a struct carrying a callback tied to a caller lifetime cannot receive
;; a reference to a same-named by-value parameter.
(defstruct CbBox
  (:lifetimes a)
  (cb (-> (& a i64) unit)))

(define (store [keep : i64] [holder : (CbBox keep)]) : unit
  (let
    [sink holder.cb]
    (sink (& keep))))

(define (main) : i64
  0)