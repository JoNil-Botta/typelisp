;; A captured tuple holding a reference escapes with the closure.
(define (mk) : (-> i64)
  (let
    [n : i64 42]
    [t : (Tuple (& n i64) i64) (tuple (& n) 0)]
    (lambda () : i64
      (deref (tuple-ref t 0)))))

(define (main) : i64
  ((mk)))