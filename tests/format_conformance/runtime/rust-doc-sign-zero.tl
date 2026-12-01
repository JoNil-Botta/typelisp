(import stdlib.format)
(import stdlib.io)

(define (main) : i64
  (io.println "{}" (format.format "Hello {:+}!" 5))
  (io.println "{}" (format.format "{:#x}!" 27))
  (io.println "{}" (format.format "{:04}" 42))
  (io.println "{}" (format.format "Hello {:05}!" 5))
  (io.println "{}" (format.format "Hello {:05}!" -5))
  (io.println "{}" (format.format "{:#010x}!" 27))
  0)