(import stdlib.ffi)

(define (main) : i64
  (let
    [a (array (cast 0 : u8))]
    [p
      (unsafe
        (ptr-addr-of (array-ref a 0)))]
    (cast (ffi.test-read-u8 p 0) : i64)))