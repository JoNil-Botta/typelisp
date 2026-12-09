;; #8890: a local binder named `program` must not satisfy `(& program i64)`.
(define (leak [cb : (-> (& program i64) unit)]) : unit
  (let
    [program : i64 42]
    (cb (& program))))

(define (main) : i64
  0)