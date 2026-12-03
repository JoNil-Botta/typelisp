;; #10433: copying an `i64` out of a box takes no reference, so a live shared
;; borrow of the contents does not conflict with it (exit 14).
(define (g [n : i64]) : i64
  (let
    [b (box n)]
    [p (& (deref b))]
    [c (deref b)]
    (+ c (deref p))))

(define (main) : i64
  (g 7))