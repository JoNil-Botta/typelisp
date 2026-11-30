;: #9090: a callback type that alone names `outer` owns it (SPEC 3.10.4): the
;: callback stands for every choice of `outer`, so it converts to a type fixed
;: to the shorter `inner`.
(define (main [callback : (-> (& outer i64) i64)]) : i64
  (let
    [inner : i64 1]
    [narrowed : (-> (& inner i64) i64) callback]
    0))