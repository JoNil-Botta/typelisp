;: Function parameters are contravariant: a callback accepting only the longer
;: reference cannot stand in for one that must accept the shortened reference.
;: `long` names `outer` outside the function type, so the callback is fixed to
;: it (#9090); see lifetime_shortening_function_owned_ok for one that owns it.
(define (main [long : (& outer i64)] [callback : (-> (& outer i64) i64)]) : i64
  (let
    [inner : i64 1]
    [too-narrow : (-> (& inner i64) i64) callback]
    0))