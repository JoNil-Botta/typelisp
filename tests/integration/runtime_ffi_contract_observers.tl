(import stdlib.byte_buf)
(import stdlib.ffi)
(import stdlib.runtime)
(import stdlib.string)

;; All inputs borrow the same live text. Each range stays inside its four bytes.
(define (copies-ok?) : bool
  (unsafe
    (let
      [a : (Ptr u8) (string-data "abcd")]
      [b : (Ptr u8) (ptr-offset a 1)]
      (and
        (string.eq (runtime.substring a 1 2) "bc")
        (string.eq (runtime.string-concat a 2 b 2) "abbc")
        (string.eq (runtime.string-concat3 a 1 b 1 a 1) "aba")
        (string.eq (runtime.string-concat4 a 1 b 1 a 1 b 1) "abab")
        (string.eq (runtime.string-concat5 a 1 b 1 a 1 b 1 a 1) "ababa")))))

;; Both prefixes fit the live caller-owned array. Its last byte is a sentinel.
(define (prefix-copies-ok?) : bool
  (let
    [storage : (__tl_dyn-array u8) (__tl_make-array u8 5)]
    [text : String "abcd"]
    [view : (& text bytes) (byte_buf.str-as-bytes (& text))]
    (set! (array-ref storage 4) (cast 77 : u8))
    (unsafe
      (let
        [dst : (MutPtr u8) (__tl_array-data storage)]
        (ffi.c-string-copy-bytes! "wxyz" dst 2)
        (ffi.c-bytes-copy-bytes! view (ptr-offset dst 2) 2)))
    (and
      (= (array-ref storage 0) (cast 119 : u8))
      (= (array-ref storage 1) (cast 120 : u8))
      (= (array-ref storage 2) (cast 97 : u8))
      (= (array-ref storage 3) (cast 98 : u8))
      (= (array-ref storage 4) (cast 77 : u8)))))

(define (main) : i64
  (let
    [binary : byte_buf.ByteBuf
      (byte_buf.push
        (byte_buf.push (byte_buf.new) (cast 97 : u8))
        (cast 0 : u8))]
    [view : (& binary bytes) (byte_buf.as-bytes (& binary))]
    (if (and
      (copies-ok?)
      (prefix-copies-ok?)
      (= (runtime.string-length "abc") 3)
      (= (runtime.string-length "") 0)
      (string.eq (runtime.int-to-string 0) "0")
      (string.eq
        (runtime.int-to-string -9223372036854775808)
        "-9223372036854775808")
      (= (ffi.c-bytes-required-bytes view) 3)
      (ffi.c-bytes-interior-nul? view)
      (not (ffi.c-string-interior-nul? ""))
      (= (ffi.c-string-required-bytes "") 1))
      42
      1)))