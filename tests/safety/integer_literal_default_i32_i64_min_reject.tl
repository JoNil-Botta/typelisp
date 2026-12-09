;; #11004: unsuffixed negative integer literal out of i32 range in unannotated `let`.
(define (main) : i64
  (let
    [x -9223372036854775808]
    (cast x : i64)))