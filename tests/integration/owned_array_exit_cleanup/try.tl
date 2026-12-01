;; A `try` error after item 2 drains item 3: 123.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(defenum Checked
  (Ok i64)
  (Err i64))

(define (check [digit : i64]) : Checked
  (if (= digit 2)
    (Err digit)
    (Ok digit)))

(define (run) : Checked
  (for [t (array (Token 1) (Token 2) (Token 3))]
    (let
      [digit : i64 t.digit]
      (cleanup-token t)
      (try (check digit))
      unit))
  (Ok 0))

(define (main) : i64
  (match (run)
    [(Err 2) cleaned]
    [_ 0]))