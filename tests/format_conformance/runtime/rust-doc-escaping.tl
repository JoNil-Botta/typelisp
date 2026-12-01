(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (io.println "{}" (format.format "Hello {{}}"))
  (io.println "{}" (format.format "{{ Hello"))
  0)