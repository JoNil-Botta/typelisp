(import template_root)
(import stdlib.io)

(define (main) : i64
  (template_root.nested (- (io.arg-count) 1)))