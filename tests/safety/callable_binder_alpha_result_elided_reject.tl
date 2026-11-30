;; #9090: pins the result-position case. The result's function type spells its
;; elided input like the outer one, and the conversion does not choose an owned
;; elided lifetime that also stands in a nested function type, so the result's
;; callback is never fixed to `y` through the outer input: the binding rejects.
(define (mk [_p : (& i64)]) : (-> (& i64) i64)
  (lambda ([q : (& i64)]) : i64
    (deref q)))

(define (main) : i64
  (let
    [y : i64 1]
    [h : (-> (& y i64) (-> (& y i64) i64)) mk]
    0))