;; compiler_object_coff.tl - COFF headers and serialization for assembled objects.
(import stdlib.iterator)
(import stdlib.byte_buf_core)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import compiler_object_layout as layout)

(defenum ResultCompilerObjectCoff
  (:must-use)
  (Ok String)
  (Err String))

(defstruct CoffSectionHeader
  (name-offset i64)
  (size i64)
  (data i64)
  (relocs i64)
  (count i64)
  (flags i64))

(define compiler-object-coff-machine-amd64 : i64
  0x8664)
(define compiler-object-coff-relocation-overflow-threshold : i64
  0xffff)

;; Keep object rendering bounded independently of the host address space.  The
;; format's pointers are u32, but allocating anything near that limit is not a
;; useful compiler workload and can make a malformed image take down the host.
(define compiler-object-coff-max-output-size : i64
  layout.compiler-object-max-file-size)
(define compiler-object-coff-section-lnk-nreloc-ovfl : i64
  0x01000000)

(define (compiler-object-coff-push-name8!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [name : (& name str)]) : unit
  (let
    [n : i64 (layout.compiler-object-layout-string-length name)]
    (for [i (iterator.range 0 8)]
      (if (< i n)
        (byte_buf_core.byte-buf-builder-push
          out
          (cast (layout.compiler-object-layout-string-ref name i) : u8))
        (layout.compiler-object-layout-push-u8! out 0)))
    unit))

(define (compiler-object-coff-relocation-count-overflows?
  [semantic-count : i64]) : bool
  (>= semantic-count compiler-object-coff-relocation-overflow-threshold))

(define (compiler-object-coff-relocation-physical-count [semantic-count : i64]) : i64
  (if (compiler-object-coff-relocation-count-overflows? semantic-count)
    (+ semantic-count 1)
    semantic-count))

;; Encode a power-of-two byte alignment as COFF IMAGE_SCN_ALIGN_*BYTES:
;; `(log2(align) + 1) << 20`, clamped to the COFF maximum of 8192 bytes.
(define (compiler-object-coff-align-flag [align : i64]) : i64
  (let
    [clamped : i64 (cond [(< align 1) 1] [(> align 8192) 8192] [else align])]
    [shift : i64 0]
    (while (and (< (shl 1 shift) clamped) (< shift 13))
      (+= shift 1))
    (shl (+ shift 1) 20)))

(define (compiler-object-coff-push-file-header!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [section-count : i64]
  [symbol-offset : i64]
  [symbol-count : i64]) : unit
  (layout.compiler-object-layout-push-u16!
    out
    compiler-object-coff-machine-amd64)
  (layout.compiler-object-layout-push-u16! out section-count)
  (layout.compiler-object-layout-push-u32! out 0)
  (layout.compiler-object-layout-push-u32! out symbol-offset)
  (layout.compiler-object-layout-push-u32! out symbol-count)
  (layout.compiler-object-layout-push-u16! out 0)
  (layout.compiler-object-layout-push-u16! out 0))

(define (compiler-object-coff-push-section-header!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [name : (& str)]
  [row : (& CoffSectionHeader)]) : unit
  (if (= row.name-offset 0)
    (compiler-object-coff-push-name8! out name)
    (compiler-object-coff-push-name8!
      out
      (& (str_cat.str-cat "/" (string.int->string row.name-offset)))))
  (layout.compiler-object-layout-push-u32! out 0)
  (layout.compiler-object-layout-push-u32! out 0)
  (layout.compiler-object-layout-push-u32! out row.size)
  (layout.compiler-object-layout-push-u32! out row.data)
  (layout.compiler-object-layout-push-u32! out row.relocs)
  (layout.compiler-object-layout-push-u32! out 0)
  (layout.compiler-object-layout-push-u16!
    out
    (if (compiler-object-coff-relocation-count-overflows? row.count)
      compiler-object-coff-relocation-overflow-threshold
      row.count))
  (layout.compiler-object-layout-push-u16! out 0)
  (layout.compiler-object-layout-push-u32! out row.flags))

(define (compiler-object-coff-render-relocation-overflow-sentinel!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [semantic-count : i64]) : unit
  (when
    (compiler-object-coff-relocation-count-overflows? semantic-count)
    ;; COFF stores the physical table-entry count in the sentinel.  The
    ;; sentinel itself has no symbol or relocation type and is not part of
    ;; the compiler's semantic relocation stream.
    (layout.compiler-object-layout-push-u32!
      out
      (compiler-object-coff-relocation-physical-count semantic-count))
    (layout.compiler-object-layout-push-u32! out 0)
    (layout.compiler-object-layout-push-u16! out 0)))

(defstruct CoffAssembly
  (names (__tl_dyn-array String))
  (contents (__tl_dyn-array byte_buf_core.ByteBufBuilder))
  (relocs byte_buf_core.ByteBufBuilder)
  (symbols byte_buf_core.ByteBufBuilder)
  (strings byte_buf_core.ByteBufBuilder))

(define (append-buffer!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [b : (& byte_buf_core.ByteBufBuilder)]) : unit
  (byte_buf_core.byte-buf-builder-append-array-range out (& b.slots) 0 b.len))

(define (serialize
  [rows : (& (__tl_dyn-array CoffSectionHeader))]
  [size : i64]
  [symbol-offset : i64]
  [symbol-count : i64]
  [assembled : (& CoffAssembly)]) : ResultCompilerObjectCoff
  (let
    [n (array-length rows)]
    [out (byte_buf_core.byte-buf-builder-with-capacity size)]
    (compiler-object-coff-push-file-header!
      (&mut out)
      n
      symbol-offset
      symbol-count)
    (for [i (iterator.range 0 n)]
      (compiler-object-coff-push-section-header!
        (&mut out)
        (& (array-ref assembled.names i))
        (& (array-ref rows i))))
    (for [i (iterator.range 0 n)]
      (append-buffer! (&mut out) (& (array-ref assembled.contents i))))
    (append-buffer! (&mut out) (& assembled.relocs))
    (append-buffer! (&mut out) (& assembled.symbols))
    (append-buffer! (&mut out) (& assembled.strings))
    (unless
      (= size out.len)
      (return (Err "COFF serialized size differs from projection")))
    (Ok (layout.compiler-object-layout-bytes-string (& out)))))