;; `break` on the last item leaves nothing unvisited: 12.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (let
    [i : i64 0]
    (for [t (array (Token 1) (Token 2))]
      (cleanup-token t)
      (+= i 1)
      (when (= i 2) (break))))
  cleaned)