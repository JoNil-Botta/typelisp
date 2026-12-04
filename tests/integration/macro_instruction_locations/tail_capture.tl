(import template_root)
(import stdlib.io)

(define (main) : i64
  (template_root.identity
    (/
      ;; The dividend has a different source line from the operation.
      42
      (- (io.arg-count) 1))))