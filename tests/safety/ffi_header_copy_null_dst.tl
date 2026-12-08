;; `ffi.c-bytes-copy!` treats a null destination as zero capacity.
(import stdlib.ffi)

(define (main) : i64
  (match (unsafe
    (ffi.c-string-copy! "abc" (ptr-null : (MutPtr u8)) 4))
    [(ffi.FfiCStringBufferTooSmall n)
      (if (= n 4)
        42
        2)]
    [_ 1]))