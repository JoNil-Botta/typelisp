(import stdlib.ffi)

(define (main) : i64
  (let
    [storage (array (cast 17 : u8) (cast 34 : u8) (cast 51 : u8))]
    (unsafe
      (let
        [middle (ptr-addr-of (array-ref storage 1))]
        [shared (ptr-cast middle : (Ptr u8))]
        (unless (= (ffi.test-read-u8 middle 0) (cast 34 : u8)) (return 1))
        (unless (= (ffi.test-read-u8 middle -1) (cast 17 : u8)) (return 2))
        (unless (= (ffi.test-read-const-u8 shared 0) (cast 34 : u8)) (return 3))
        (unless (= (ffi.test-read-const-u8 shared 1) (cast 51 : u8)) (return 4))
        (ffi.test-write-u8! middle 0 511)))
    (unless (= (array-ref storage 1) (cast 255 : u8)) (return 5))
    (unless (= (array-ref storage 0) (cast 17 : u8)) (return 6))
    (unless (= (array-ref storage 2) (cast 51 : u8)) (return 7))
    42))