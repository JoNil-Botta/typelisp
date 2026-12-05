(import stdlib.string)

(define (record [_digit : i64]) : unit
  unit)

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (let
    [owned (Token 7)]
    (with-arena
      phase
      (let
        [t : (Tuple Token String) (tuple owned (string.copy "abc"))]
        (string.string-length (& (tuple-ref t 1)))))))