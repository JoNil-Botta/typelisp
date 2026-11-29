(import stdlib.string)
(import stdlib.sync)
(import (sync.mutex String) as text)

(define (exchange [guard : (& text.Guard)]) : String
  (text.replace! guard (string.append "default" "-arena")))

(define (main) : i64
  0)