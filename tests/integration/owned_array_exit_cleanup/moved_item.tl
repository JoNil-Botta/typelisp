;; A moved item transfers its cleanup: the first token moves into a pair
;; (whose cleanup runs b, then a: 9 then 1), and the unvisited 2 and 3 are
;; drained once: 9123.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(defstruct Pair
  (:cleanup cleanup-pair)
  (a Token (:owned))
  (b Token (:owned)))

(define (main) : i64
  (for [t (array (Token 1) (Token 2) (Token 3))]
    (cleanup-pair (Pair t (Token 9)))
    (break))
  (if (= cleaned 9123)
    42
    1))