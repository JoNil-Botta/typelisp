;; An inner lambda re-captures a reference and escapes through the outer lambda's result.
(define (mk) : (-> (-> i64))
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    (lambda () : (-> i64)
      (lambda () : i64
        (deref r)))))

(define (main) : i64
  (((mk))))