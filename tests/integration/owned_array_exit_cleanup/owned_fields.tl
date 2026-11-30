;; A struct with owned cleanup-owning fields: its own cleanup runs for the
;; unvisited pair (fields in the same order as the visited one): 2143.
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
  (for [p (array (Pair (Token 1) (Token 2)) (Pair (Token 3) (Token 4)))]
    (cleanup-pair p)
    (break))
  (if (= cleaned 2143)
    42
    1))