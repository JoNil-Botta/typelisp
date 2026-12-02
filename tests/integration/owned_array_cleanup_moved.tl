;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; An array of owners moved out of a function and on to another `let` keeps
;; one obligation: the receiver drains it, each element cleaned once.
(define (make-tokens) : (Array Token 3)
  (let
    [tokens (array (Token 1) (Token 2) (Token 3))]
    tokens))

(define (main) : i64
  (let
    [first (make-tokens)]
    [second first]
    (for [token second]
      (cleanup-token token)))
  cleaned)