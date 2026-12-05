;; Render structured data records as final assembly text.
(import stdlib.iterator)
(import stdlib.byte_buf_core)
(import stdlib.string)
(import compiler_object as cobj)
(cfg test (import stdlib.test))

(define compiler-object-asm-hex-digits : String
  "0123456789abcdef")

(define (compiler-object-asm-append!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [text : String]) : unit
  (byte_buf_core.byte-buf-builder-append-string out text))

(define (compiler-object-asm-append-int!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [value : i64]) : unit
  (compiler-object-asm-append! out (string.int->string value)))

(define (compiler-object-asm-push-char!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [value : char]) : unit
  (byte_buf_core.byte-buf-builder-push out (cast value : u8)))

(define (compiler-object-asm-append-hex-byte!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [value : i64]) : unit
  (compiler-object-asm-append! out "0x")
  (compiler-object-asm-push-char!
    out
    (string.string-ref
      compiler-object-asm-hex-digits
      (bit-and (shr value 4) 15)))
  (compiler-object-asm-push-char!
    out
    (string.string-ref compiler-object-asm-hex-digits (bit-and value 15))))

(define (compiler-object-asm-append-bytes!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [bytes : String]) : unit
  (let
    [count : i64 (string.string-length bytes)]
    [index : i64 0]
    (while (< index count)
      (let
        [line-count : i64
          (if (< (- count index) 16)
            (- count index)
            16)]
        (compiler-object-asm-append! out "    .byte ")
        (for [line-index (iterator.range 0 line-count)]
          (if (> line-index 0)
            (compiler-object-asm-push-char! out ',')
            unit)
          (compiler-object-asm-append-hex-byte!
            out
            (bit-and
              (cast (string.string-ref bytes (+ index line-index)) : i64)
              255)))
        (compiler-object-asm-push-char! out '\n')
        (+= index line-count)))
    unit))

(define (compiler-object-asm-append-label!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [label : String]) : unit
  (compiler-object-asm-append! out label)
  (compiler-object-asm-append! out ":\n"))

(define (compiler-object-asm-render-data-record!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [record : cobj.CompilerObjectDataRecord]) : unit
  (match record
    [(Label label) (compiler-object-asm-append-label! out label)]
    [(Align alignment)
      (compiler-object-asm-append! out "    .balign ")
      (compiler-object-asm-append-int! out alignment)
      (compiler-object-asm-push-char! out '\n')]
    [(Bytes bytes) (compiler-object-asm-append-bytes! out bytes)]
    [(String text)
      (compiler-object-asm-append-bytes! out text)
      (compiler-object-asm-append! out "    .byte 0\n")]
    [(F64 bits)
      (compiler-object-asm-append! out "    .quad ")
      (compiler-object-asm-append-int! out (cast bits : i64))
      (compiler-object-asm-push-char! out '\n')]
    [(F32 bits)
      (compiler-object-asm-append! out "    .long ")
      (compiler-object-asm-append-int! out (cast bits : i64))
      (compiler-object-asm-push-char! out '\n')]
    [(I64 value)
      (compiler-object-asm-append! out "    .quad ")
      (compiler-object-asm-append-int! out value)
      (compiler-object-asm-push-char! out '\n')]
    [(Zero count)
      (compiler-object-asm-append! out "    .zero ")
      (compiler-object-asm-append-int! out count)
      (compiler-object-asm-push-char! out '\n')]
    [(SymbolAddress target)
      (compiler-object-asm-append! out "    .quad ")
      (compiler-object-asm-append! out target)
      (compiler-object-asm-push-char! out '\n')]
    [(SymbolRva32 target)
      (compiler-object-asm-append! out "    .rva ")
      (compiler-object-asm-append! out target)
      (compiler-object-asm-push-char! out '\n')]))

(cfg
  test
  (define (compiler-object-asm-interior-nul-string) : String
    (let
      [out : byte_buf_core.ByteBufBuilder
        (byte_buf_core.byte-buf-builder-with-capacity 3)]
      (byte_buf_core.byte-buf-builder-push (&mut out) 0x61)
      (byte_buf_core.byte-buf-builder-push (&mut out) 0)
      (byte_buf_core.byte-buf-builder-push (&mut out) 0x62)
      (byte_buf_core.byte-buf-builder-finish-string (& out)))))

(cfg
  test
  (test
    compiler-object-asm-string-record-layout
    (let
      [out : byte_buf_core.ByteBufBuilder
        (byte_buf_core.byte-buf-builder-with-capacity 64)]
      [_empty : unit
        (compiler-object-asm-render-data-record! (&mut out) (String ""))]
      [_interior-nul : unit
        (compiler-object-asm-render-data-record!
          (&mut out)
          (String (compiler-object-asm-interior-nul-string)))]
      [rendered : String (byte_buf_core.byte-buf-builder-finish-string (& out))]
      (test.assert-true
        (string.eq
          rendered
          "    .byte 0\n    .byte 0x61,0x00,0x62\n    .byte 0\n")
        "structured assembly string records include one terminal zero"))))