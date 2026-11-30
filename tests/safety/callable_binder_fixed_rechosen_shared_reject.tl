;; #9098: as callable_binder_fixed_rechosen_let_reject, with two parameters
;; sharing the fixed lifetime.
(define (pick [p : (& s i64)] [long : (& keep i64)]) : (& keep i64)
  (let
    [select
      (lambda ([q : (& s i64)] [r : (& s i64)]) : (& s i64)
        p)]
    (select long long)))

(define (main) : i64
  0)