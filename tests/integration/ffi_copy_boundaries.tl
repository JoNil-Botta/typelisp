(import stdlib.byte_buf)
(import stdlib.ffi)
(import stdlib.iterator)
(import stdlib.runtime)

(define evaluations : i64
  0)

(define (sample) : String
  (+= evaluations 1)
  "sample")

;; The caller owns dst and the inner arena owns the source. Only dst is
;; inspected after the inner arena goes away.
(unsafe
  (define (copy-local-prefix! [dst : (MutPtr u8)]) : unit
    (let
      [text : String (ffi.test-string-with-nul)]
      [view : (& text bytes) (byte_buf.str-as-bytes (& text))]
      (unsafe
        (ffi.c-bytes-copy-bytes! view dst 3)
        (ffi.c-string-copy-bytes! text (ptr-offset dst 3) 2)))))

(define (main) : i64
  (let
    [storage : (__tl_dyn-array u8) (__tl_make-array u8 8)]
    [text : String (ffi.test-string-with-nul)]
    [view : (& text bytes) (byte_buf.str-as-bytes (& text))]
    [dst : (MutPtr u8)
      (unsafe
        (__tl_array-data storage))]
    (for [i (iterator.range 0 8)]
      (set! (array-ref storage i) (cast 77 : u8)))
    (let
      [rejected
        (unsafe
          (ffi.c-bytes-copy! view dst 0))]
      (unless
        (match rejected
          [(FfiCStringInteriorNul) true]
          [_ false])
        (return 1)))
    (let
      [short
        (unsafe
          (ffi.c-string-copy! (sample) dst 6))]
      (unless
        (match short
          [(FfiCStringBufferTooSmall n) (= n 7)]
          [_ false])
        (return 2)))
    (for [i (iterator.range 0 8)]
      (unless (= (array-ref storage i) (cast 77 : u8)) (return 3)))
    (unless (= evaluations 1) (return 10))
    (let
      [ok
        (unsafe
          (ffi.c-string-copy! (sample) dst 7))]
      (unless
        (match ok
          [(FfiCStringCopyOk n) (= n 7)]
          [_ false])
        (return 4)))
    (unless (= evaluations 2) (return 5))
    (unless (= (array-ref storage 6) (cast 0 : u8)) (return 6))
    (unless (= (array-ref storage 7) (cast 77 : u8)) (return 7))
    (unsafe
      (let
        [ptr : (Ptr u8) (ptr-cast dst : (Ptr u8))]
        (unless
          (= (runtime.ptr-arg (ptr-offset ptr 1)) (+ (runtime.ptr-arg ptr) 1))
          (return 8))
        (unless (= (runtime.ptr-arg (ptr-null : (Ptr u8))) 0) (return 9))))
    (with-arena
      scratch
      (unsafe
        (copy-local-prefix! dst)))
    (unless (= (array-ref storage 0) (cast 97 : u8)) (return 11))
    (unless (= (array-ref storage 1) (cast 0 : u8)) (return 12))
    (unless (= (array-ref storage 2) (cast 98 : u8)) (return 13))
    (unless (= (array-ref storage 3) (cast 97 : u8)) (return 14))
    (unless (= (array-ref storage 4) (cast 0 : u8)) (return 15))
    (unless (= (array-ref storage 5) (cast 'e' : u8)) (return 16))
    42))