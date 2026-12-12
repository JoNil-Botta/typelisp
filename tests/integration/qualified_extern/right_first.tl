(import right as b)
(import left as a)

(define (main) : i64
  (unsafe
    (let
      [p : (Ptr u8) (string-data "")]
      (if (and (= ((a.fetch) p) 42) (= ((b.fetch) p) 1))
        42
        1))))