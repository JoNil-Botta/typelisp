;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (make-tokens) : (Array Token 2)
  (array (Token 1) (Token 2)))

;; The enum's cleanup cleans only payloads with cleanup metadata: a plain
;; array of owners would be dropped.
(defenum Holder
  (:cleanup cleanup-holder)
  (Items (Array Token 2))
  (Nothing))

(define (main) : i64
  (let
    [h (Holder.Items (make-tokens))]
    (cleanup-holder h))
  cleaned)