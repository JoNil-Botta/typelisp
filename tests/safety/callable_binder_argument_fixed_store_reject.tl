;; #9098: the callback type owns `outer` and fixes `k`. A lambda fixed to the
;; visible `v` in both places would store the callee's short argument in `cell`.
(defstruct RefBox
  (:lifetimes keep)
  (value (& keep i64)))

(define (run
  [cb : (-> (&mut h (RefBox k)) (& outer i64) unit)]
  [b : (&mut hb (RefBox k))]) : unit
  (let
    [g
      (lambda ([q : (& i64)]) : unit
        (cb b q))]
    [x : i64 7]
    (g (& x))))

(define (main) : i64
  (let
    [v : i64 42]
    [cell : (RefBox v) (RefBox (& v))]
    (run
      (lambda ([h : (&mut (RefBox v))] [q : (& v i64)]) : unit
        (set! h.value q))
      (&mut cell))
    (deref cell.value)))