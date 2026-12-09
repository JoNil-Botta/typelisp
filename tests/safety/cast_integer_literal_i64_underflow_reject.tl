;; #10912: integer literal smaller than i64::MIN under `cast` is rejected at its span.
(define (main) : i64
  (cast -9223372036854775809 : i64))