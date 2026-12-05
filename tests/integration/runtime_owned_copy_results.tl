(import stdlib.runtime)
(import stdlib.string)

(define (main) : i64
  (let
    [source : (__tl_dyn-array u8) (__tl_make-array u8 2)]
    (set! (array-ref source 0) (cast 65 : u8))
    (set! (array-ref source 1) (cast 66 : u8))
    (unsafe
      (let
        [a : (Ptr u8) (ptr-cast (__tl_array-data source) : (Ptr u8))]
        [b : (Ptr u8) (ptr-offset a 1)]
        [sub : String (runtime.substring a 1 1)]
        [two : String (runtime.string-concat a 2 b 1)]
        [three : String (runtime.string-concat3 a 1 b 0 a 2)]
        [four : String (runtime.string-concat4 b 1 a 0 a 1 a 2)]
        [five : String (runtime.string-concat5 a 0 b 1 a 1 b 0 a 2)]
        (set! (array-ref source 0) (cast 88 : u8))
        (set! (array-ref source 1) (cast 89 : u8))
        (unless (string.eq sub "B") (return 1))
        (unless (string.eq two "ABB") (return 2))
        (unless (string.eq three "AAB") (return 3))
        (unless (string.eq four "BAAB") (return 4))
        (unless (string.eq five "BAAB") (return 5))
        (unless (string.eq (runtime.substring a 0 0) "") (return 6))))
    (let
      [small : String (runtime.int-to-string 9)]
      [large : String (runtime.int-to-string 9223372036854775807)]
      (unless (string.eq small "9") (return 7))
      (unless (string.eq large "9223372036854775807") (return 8)))
    42))