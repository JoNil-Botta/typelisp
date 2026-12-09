;; #8890: a local binder named like a caller signature lifetime cannot pass its
;; reference to a callback fixed to that caller lifetime.
(define (store [p : (& keep i64)] [sink : (-> (& keep i64) unit)]) : unit
  (let
    [keep : i64 5]
    (sink (& keep))))

(define (main) : i64
  0)