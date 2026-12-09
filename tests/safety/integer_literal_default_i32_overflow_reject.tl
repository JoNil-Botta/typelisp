;; #11004: unsuffixed integer literal out of i32 range in unannotated `let`.
(define (main) : i64
  (let
    [x 3000000000]
    (cast x : i64)))