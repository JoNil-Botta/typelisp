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

(define (take [_t : Token]) : unit
  unit)

;; An element moved out of an array owner carries its obligation into the
;; parameter, which must discharge it.
(define (main) : i64
  (let
    [a (make-tokens)]
    (take (array-ref a 0))
    (cleanup-token (array-ref a 1)))
  cleaned)