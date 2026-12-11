;; Adversarial check: cleanup obligation left undischarged at end of let scope.
(define cleaned : i64
  0)

(define (close-handle [tag : i64]) : unit
  (set! cleaned (+ cleaned tag)))

(defstruct Guard
  (:cleanup close-guard)
  (tag i64 (:cleanup close-handle)))

(define (main) : i64
  (let
    [guard (Guard 1)]
    0))