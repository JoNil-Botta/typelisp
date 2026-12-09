;; #8890: a by-value parameter named like a callback's signature lifetime
;; cannot pass its stack address to that callback.
(define (store [keep : i64] [sink : (-> (& keep i64) unit)]) : unit
  (sink (& keep)))

(define (main) : i64
  0)