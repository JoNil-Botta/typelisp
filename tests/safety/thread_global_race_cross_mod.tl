;; Helper module for cross-module spawned-task global-race safety tests.
(define shared : i64
  0)
(define unannotated-const
  42)

(defenum Mode
  (G))

(define (bump!) : i64
  (+= shared 1)
  shared)