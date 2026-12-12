(import left as a)
(import right as b)

;; The two getters return callbacks that ignore their argument and return
;; 42 and 1 respectively. Check each result so swapping the calls also fails.
(define (main) : i64
  (unsafe
    (let
      [p : (Ptr u8) (string-data "")]
      (if (and (= ((a.fetch) p) 42) (= ((b.fetch) p) 1))
        42
        1))))