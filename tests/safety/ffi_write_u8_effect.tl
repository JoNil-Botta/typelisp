(import stdlib.ffi)

(define (main) : i64
  (let
    [a (array (cast 0 : u8))]
    [p
      (unsafe
        (ptr-addr-of (array-ref a 0)))]
    (ffi.test-write-u8! p 0 7)
    42))