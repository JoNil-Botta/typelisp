;; One function owns abort rows from two paths, the second between two rows
;; of the first. Every row must report its own path, whichever row heads the
;; function's rows after cold-stub placement.
(import helper)
(import stdlib.io)
(import stdlib.string)

(define (mixed [a : i64] [b : i64] [c : i64]) : i64
  (+ (/ 70 a) (+ (helper.helper-ratio b) (/ 72 c))))

(define (main) : i64
  (mixed
    (string.>int (io.arg 1))
    (string.>int (io.arg 2))
    (string.>int (io.arg 3))))