(import stdlib.format)
(import stdlib.string)

(define (spelling [byte : i64] [quote : i64]) : String
  (cond
    [(= byte 0) "\\0"]
    [(= byte 9) "\\t"]
    [(= byte 10) "\\n"]
    [(= byte 13) "\\r"]
    [(= byte 92) "\\\\"]
    [(= byte quote)
      (if (= quote 34)
        "\\\""
        "\\'")]
    [(and (>= byte 32) (< byte 127)) "literal"]
    [else "hex"]))

(define (one-byte? [value : i64] [quote : i64]) : bool
  (let
    [byte (cast value : u8)]
    [delimiter (cast quote : u8)]
    [code (format.format-debug-byte-class byte delimiter)]
    [spelled (spelling value quote)]
    [digits "0123456789abcdef"]
    [hex? (string.eq spelled "hex")]
    [literal? (string.eq spelled "literal")]
    [width : i64
      (if hex?
        4
        (if literal?
          1
          2))]
    [guard (cast 165 : u8)]
    [dst (array guard guard guard guard guard guard)]
    [src (array guard byte guard)]
    [end : i64 0]
    (unsafe
      (let
        [base (ptr-cast (ptr-addr-of (array-ref src 0)) : (Ptr u8))]
        [out (ptr-addr-of (array-ref dst 0))]
        (unless
          (= (format.format-debug-source-byte base 1 guard false) byte)
          (return false))
        (unless
          (=
            (format.format-debug-source-byte (ptr-null : (Ptr u8)) 0 byte true)
            byte)
          (return false))
        (unless
          (=
            (format.format-debug-rendered-length
              (ptr-offset base 1)
              1
              guard
              false
              delimiter)
            (+ 2 width))
          (return false))
        (set! end (format.format-debug-write-byte! out 1 byte code))))
    (unless (= end (+ width 1)) (return false))
    (unless (= (array-ref dst 0) guard) (return false))
    (let
      [i end]
      (while (< i (array-length dst))
        (unless (= (array-ref dst i) guard) (return false))
        (+= i 1)))
    (cond
      [literal? (= (array-ref dst 1) byte)]
      [hex?
        (and
          (= (array-ref dst 1) (cast 92 : u8))
          (= (array-ref dst 2) (cast 120 : u8))
          (= (array-ref dst 3) (cast (string-ref digits (/ value 16)) : u8))
          (= (array-ref dst 4) (cast (string-ref digits (% value 16)) : u8)))]
      [else
        (and
          (= (array-ref dst 1) (cast (string-ref spelled 0) : u8))
          (= (array-ref dst 2) (cast (string-ref spelled 1) : u8)))])))

(define (main) : i64
  (let
    [i : i64 0]
    (while (< i 256)
      (unless (one-byte? i 34) (return 1))
      (unless (one-byte? i 39) (return 2))
      (+= i 1)))
  (unsafe
    (unless
      (=
        (format.format-debug-rendered-length
          (ptr-null : (Ptr u8))
          0
          (cast 0 : u8)
          false
          (cast 34 : u8))
        2)
      (return 3)))
  42)