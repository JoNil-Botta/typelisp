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

;; Box contents taken by a pattern, from drained boxes, a let-bound box and
;; an array inside a tuple, are each cleaned once: 12312. The exit code is
;; `cleaned` less 12300, so it fits in the 8 bits every host keeps: 12.
(define (main) : i64
  (for [boxed (array (box (Token 1)) (box (Token 2)))]
    (match boxed
      [(box t) (cleanup-token t)]))
  (let
    [b (box (Token 3))]
    (match b
      [(box t) (cleanup-token t)]))
  (let
    [p (tuple (make-tokens) 4)]
    (match p
      [(tuple arr _)
        (for [t arr]
          (cleanup-token t))]))
  (- cleaned 12300))