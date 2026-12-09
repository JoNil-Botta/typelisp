;; #11143 negative control: out-of-range `u8` literal inside `with-arena` is rejected.
(define (main) : i64
  (let
    [u : u8 (with-arena r 300)]
    (cast u : i64)))