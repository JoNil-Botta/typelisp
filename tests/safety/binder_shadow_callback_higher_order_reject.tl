;; #8890: local `keep` cannot stand in for caller signature lifetime `keep`
;; through a higher-order callback helper.
(define (use-fixed-rev [cb : (-> (& x i64) unit)] [p : (& x i64)]) : unit
  (cb p))

(define (store [p : (& keep i64)] [sink : (-> (& keep i64) unit)]) : unit
  (let
    [keep : i64 5]
    (use-fixed-rev sink (& keep))))

(define (main) : i64
  0)