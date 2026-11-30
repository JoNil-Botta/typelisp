;; #9098: `a` is named only inside function types, so each of them owns it and
;; a value of such a type can be let-bound.
(define (same [first : (-> (& a i64) i64)] [_second : (-> (& a i64) i64)]) : i64
  (let
    [_alias : (-> (& a i64) i64) first]
    0))

(define (identity [p : (& value i64)]) : i64
  (deref p))

(define (main) : i64
  (+ (same identity identity) 42))