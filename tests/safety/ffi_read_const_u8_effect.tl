(import stdlib.ffi)

(define (main) : i64
  (let
    [a (array (cast 0 : u8))]
    [p
      (unsafe
        (ptr-cast (ptr-addr-of (array-ref a 0)) : (Ptr u8)))]
    (cast (ffi.test-read-const-u8 p 0) : i64)))