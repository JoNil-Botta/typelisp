;; #9098: a lambda cannot hand a captured reference out under a lifetime it
;; owns: the ownership graph relies on it.
(define (pick [p : (& keep i64)] [long : (& keep i64)]) : (& keep i64)
  (let
    [select
      (lambda ([q : (& fresh i64)]) : (& fresh i64)
        p)]
    (select long)))

(define (main) : i64
  0)