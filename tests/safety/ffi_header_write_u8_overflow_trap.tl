;; `ffi.test-write-u8!` traps on a value outside 0..255 instead of truncating it.
(import stdlib.ffi)

(define (main) : i64
  (let
    [a (array (cast 0 : u8))]
    [p
      (unsafe
        (ptr-addr-of (array-ref a 0)))]
    (unsafe
      (ffi.test-write-u8! p 0 300))
    (cast (array-ref a 0) : i64)))