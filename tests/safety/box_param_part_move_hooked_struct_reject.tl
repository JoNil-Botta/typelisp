(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(defstruct Res
  (:cleanup cleanup-res)
  (t Token (:owned))
  (fd i64 (:cleanup record)))

(define (f [bx : (Box Res)]) : unit
  (cleanup-token (deref bx).t))

(define (main) : i64
  (f (box (Res (Token 1) 9)))
  cleaned)