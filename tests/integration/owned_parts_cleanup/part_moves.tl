;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; Slots moved out of a tuple owner into a `let` and into the cleanup are
;; each cleaned once: 12.
(define (main) : i64
  (let
    [pair (tuple (Token 1) (Token 2))]
    (let
      [x (tuple-ref pair 0)]
      (cleanup-token x))
    (cleanup-token (tuple-ref pair 1)))
  cleaned)