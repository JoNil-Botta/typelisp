;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(defenum Maybe
  (:cleanup cleanup-maybe)
  (Just Token (:owned))
  (Nothing))

(define (pick [n : i64]) : Maybe
  (if (= n 0)
    Maybe.Nothing
    (Maybe.Just (Token n))))

(define (main) : i64
  (match (pick 1)
    [(Maybe.Just t) (cleanup-token t)]
    [(Maybe.Nothing) unit])
  (match (pick 0)
    [(Maybe.Just t) (cleanup-token t)]
    [(Maybe.Nothing) unit])
  (match (pick 2)
    [(Maybe.Just t) (cleanup-token t)]
    [(Maybe.Nothing) unit])
  cleaned)