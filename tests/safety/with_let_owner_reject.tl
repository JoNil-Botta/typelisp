;; Control without macros: an ordinary `let` cannot take a value an active
;; `with` owner still cleans (#10782).
(defstruct Res
  (:cleanup drop-res)
  (n i64))

(define (main) : i64
  (with
    ([r (Res 1) drop-res])
    (let
      [x r]
      0)))