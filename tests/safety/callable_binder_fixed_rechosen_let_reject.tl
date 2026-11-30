;; #9098: as callable_binder_fixed_rechosen_direct_reject, through a let-bound
;; lambda.
(define (pick [p : (& s i64)] [long : (& keep i64)]) : (& keep i64)
  (let
    [select
      (lambda ([q : (& s i64)]) : (& s i64)
        p)]
    (select long)))

(define (main) : i64
  (let
    [long : i64 42]
    [got : (& long i64)
      (let
        [short : i64 7]
        (pick (& short) (& long)))]
    (deref got)))