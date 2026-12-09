;; #8890: a nested lambda binding a local of the same name as a captured
;; callback's caller lifetime cannot pass the local's reference to it.
(define (store [p : (& keep i64)] [sink : (-> (& keep i64) unit)]) : unit
  (let
    [f
      (lambda ([keep : i64]) : unit
        (sink (& keep)))]
    (f 5)))

(define (main) : i64
  0)