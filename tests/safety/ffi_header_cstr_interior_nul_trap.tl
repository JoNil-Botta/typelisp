;; `ffi.cstr` traps on an interior NUL instead of handing C a NULL pointer.
(import stdlib.ffi)

(define (main) : i64
  (if (ptr-null? (ffi.cstr (ffi.test-string-with-nul)))
    3
    0))