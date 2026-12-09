;; #8890: a by-value parameter named like a callback's signature lifetime
;; cannot escape through a higher-order callback helper.
(define (use-fixed-rev [cb : (-> (& x i64) unit)] [p : (& x i64)]) : unit
  (cb p))

(define (store [keep : i64] [sink : (-> (& keep i64) unit)]) : unit
  (use-fixed-rev sink (& keep)))

(define (main) : i64
  0)