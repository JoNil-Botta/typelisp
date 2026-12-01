(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (io.println "{}" (format.format "Hello {:<5}!" "x"))
  (io.println "{}" (format.format "Hello {:-<5}!" "x"))
  (io.println "{}" (format.format "Hello {:^5}!" "x"))
  (io.println "{}" (format.format "Hello {:>5}!" "x"))
  0)