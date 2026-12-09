;; #8890: persistent mode-0 top-level Def with shadowed local binder keeps
;; outer binder lifetime identity cleanly.
(define g : i64
  (let
    [a : i64 1]
    [p : (& a i64) (& a)]
    (let
      [t
        (tuple
          (let
            [a : i64 2]
            p)
          0)]
      (deref (tuple-ref t 0)))))

(define (main) : i64
  g)