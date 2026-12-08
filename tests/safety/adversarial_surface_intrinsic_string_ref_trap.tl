;; The private string-ref fallback is bounds-checked.
(define (main) : i64
  (let
    [s "abc"]
    (cast (__tl_string_ref s 100000) : i64)))