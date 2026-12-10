;; #10912: integer literal wider than u64 under `cast` is rejected at its span.
(define (main) : i64
  (cast 18446744073709551617 : i64))