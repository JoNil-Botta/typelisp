;; String indexing is bounds-checked through the public stdlib wrapper.
(import stdlib.string)

(define (main) : i64
  (let
    [s "abc"]
    (cast (string.string-ref s 100000) : i64)))