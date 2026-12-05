;; #9292 twin: the box a `with` scope owns is partly moved when the scope
;; cleans it.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (drop-tokens [b : (Box (Tuple Token Token))]) : unit
  (match b
    [(box (tuple x y))
      (begin
        (cleanup-token x)
        (cleanup-token y))]))

(define (main) : i64
  (with
    ([t (box (tuple (Token 1) (Token 2))) drop-tokens])
    (cleanup-token (tuple-ref (deref t) 0)))
  cleaned)