;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; A parameter takes over an obligation (#6947): passing an array of owners by
;; value to a function that drains it cleans each exactly once.
(define (drain-tokens [tokens : (Array Token 2)]) : unit
  (for [token tokens]
    (cleanup-token token)))

(define (main) : i64
  (let
    [tokens (array (Token 1) (Token 2))]
    (drain-tokens tokens))
  cleaned)