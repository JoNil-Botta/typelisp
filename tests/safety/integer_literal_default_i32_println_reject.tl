;; #11004: unsuffixed integer literal out of i32 range in `io.println`.
(import stdlib.io)

(define (main) : i64
  (io.println 3000000000)
  0)