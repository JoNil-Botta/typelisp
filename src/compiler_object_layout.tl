;; compiler_object_layout.tl - Little-endian byte pushers, padding, data-record
;; layout and name/alignment checks shared by the object writers and linkers.
(import stdlib.iterator)
(import stdlib.byte_buf_core)
(import stdlib.string)
(import compiler_object as cobj)

(define compiler-object-max-file-size : i64
  1073741824)

(define (compiler-object-layout-string-length [text : (& text str)]) : i64
  (string.string-length text))

(define (compiler-object-layout-string-ref [text : (& text str)] [index : i64]) : char
  (string.string-ref text index))

(define (compiler-object-layout-push-u8!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [value : i64]) : unit
  (byte_buf_core.byte-buf-builder-push out (cast (bit-and value 0xff) : u8)))

(define (compiler-object-layout-push-u16!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [value : i64]) : unit
  (compiler-object-layout-push-u8! out value)
  (compiler-object-layout-push-u8! out (shr value 8)))

(define (compiler-object-layout-push-u32!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [value : i64]) : unit
  (compiler-object-layout-push-u8! out value)
  (compiler-object-layout-push-u8! out (shr value 8))
  (compiler-object-layout-push-u8! out (shr value 16))
  (compiler-object-layout-push-u8! out (shr value 24)))

(define (compiler-object-layout-push-u64!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [value : i64]) : unit
  (compiler-object-layout-push-u32! out value)
  (compiler-object-layout-push-u32! out (shr value 32)))

(define (compiler-object-layout-push-zeroes!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [count : i64]) : unit
  (for [i (iterator.range 0 count)]
    (compiler-object-layout-push-u8! out 0))
  unit)

(define (compiler-object-layout-push-string-bytes!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [text : (& text str)]) : unit
  (let
    [n : i64 (compiler-object-layout-string-length text)]
    [start : i64 out.len]
    (byte_buf_core.byte-buf-builder-reserve out n)
    ;; The reserve leaves `n` writable bytes past the live prefix, and the
    ;; builder never shares storage with the source text.
    (unsafe
      (string.str-copy-bytes-into
        (string-data text)
        (ptr-cast (__tl_array-data out.slots) : (MutPtr u8))
        start
        n))
    (set! out.len (+ start n))))

;; Copy `count` bytes between two distinct arrays with one range check per
;; side and a single bulk move.
(define (compiler-object-layout-copy-bytes!
  [dst : (&mut dst (__tl_dyn-array u8))]
  [dst-start : i64]
  [src : (& src (__tl_dyn-array u8))]
  [src-start : i64]
  [count : i64]) : unit
  (byte_buf_core.byte-buf-builder-check-range
    (array-length dst)
    dst-start
    count)
  (byte_buf_core.byte-buf-builder-check-range
    (array-length src)
    src-start
    count)
  (unsafe
    (string.str-copy-bytes-into
      (ptr-offset (ptr-cast (__tl_array-data (deref src)) : (Ptr u8)) src-start)
      (ptr-cast (__tl_array-data (deref dst)) : (MutPtr u8))
      dst-start
      count)))

(define (compiler-object-layout-align-offset [offset : i64] [align : i64]) : i64
  (if (<= align 1)
    offset
    (let
      [rem : i64 (% offset align)]
      (if (= rem 0)
        offset
        (+ offset (- align rem))))))

(define (compiler-object-layout-render-padding-to!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [offset : i64]) : unit
  (compiler-object-layout-push-zeroes! out (- offset out.len)))

(define (compiler-object-layout-bytes-string
  [out : (& out byte_buf_core.ByteBufBuilder)]) : String
  (byte_buf_core.byte-buf-builder-finish-string out))

(define (compiler-object-layout-data-label-offset-from
  [records : (& records cobj.CompilerObjectDataRecordList)]
  [label : (& str)]
  [offset : i64]) : i64
  (let
    [count : i64 (cobj.compiler-object-data-record-list-count records)]
    [index : i64 0]
    [cur-offset : i64 offset]
    [result : i64 -1]
    [done : bool false]
    (while (and (not done) (< index count))
      (let
        [record : cobj.CompilerObjectDataRecord
          (cobj.compiler-object-data-record-list-ref records index)]
        (match (& record)
          [(Label found)
            (if (string.eq found label)
              (begin
                (set! result cur-offset)
                (set! done true))
              (+= index 1))]
          [_
            (set!
              cur-offset
              (cobj.compiler-object-data-record-end-offset
                (& record)
                cur-offset))
            (+= index 1)])))
    result))

(define (compiler-object-layout-render-data-record!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [record : cobj.CompilerObjectDataRecord]
  [offset : i64]) : i64
  (match record
    [(Label _) offset]
    [(Align align)
      (let
        [aligned : i64 (compiler-object-layout-align-offset offset align)]
        (compiler-object-layout-push-zeroes! out (- aligned offset))
        aligned)]
    [(Bytes bytes)
      (compiler-object-layout-push-string-bytes! out bytes)
      (+ offset (compiler-object-layout-string-length bytes))]
    [(String text)
      (compiler-object-layout-push-string-bytes! out text)
      (compiler-object-layout-push-u8! out 0)
      (cobj.compiler-object-data-record-end-offset (& (String text)) offset)]
    [(F64 bits)
      (compiler-object-layout-push-u64! out (cast bits : i64))
      (+ offset 8)]
    [(F32 bits)
      (compiler-object-layout-push-u32! out (cast bits : i64))
      (+ offset 4)]
    [(I64 value)
      (compiler-object-layout-push-u64! out value)
      (+ offset 8)]
    [(Zero count)
      (compiler-object-layout-push-zeroes! out count)
      (+ offset count)]
    [(SymbolAddress _)
      (compiler-object-layout-push-u64! out 0)
      (+ offset 8)]
    [(SymbolRva32 _)
      (compiler-object-layout-push-u32! out 0)
      (+ offset 4)]))

(define (compiler-object-layout-render-data-records!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [records : (& cobj.CompilerObjectDataRecordList)]
  [offset : i64]) : i64
  (let
    [count : i64 (cobj.compiler-object-data-record-list-count records)]
    [cur-offset : i64 offset]
    (for [index (iterator.range 0 count)]
      (set!
        cur-offset
        (compiler-object-layout-render-data-record!
          out
          (cobj.compiler-object-data-record-list-ref records index)
          cur-offset)))
    cur-offset))

;; Push the bytes HEX spells, two hex digits per byte.
(define (compiler-object-layout-push-hex!
  [out : (&mut out byte_buf_core.ByteBufBuilder)]
  [hex : (& hex str)]) : unit
  (let
    [i : i64 0]
    [n : i64 (compiler-object-layout-string-length hex)]
    (while (< (+ i 1) n)
      (compiler-object-layout-push-u8!
        out
        (+
          (* 16 (compiler-object-layout-hex-digit hex i))
          (compiler-object-layout-hex-digit hex (+ i 1))))
      (+= i 2))
    unit))

(define (compiler-object-layout-hex-digit [hex : (& hex str)] [index : i64]) : i64
  (let
    [c : char (compiler-object-layout-string-ref hex index)]
    (cond
      [(and (>= c '0') (<= c '9')) (- (cast c : i64) (cast '0' : i64))]
      [(and (>= c 'a') (<= c 'f')) (+ 10 (- (cast c : i64) (cast 'a' : i64)))]
      [(and (>= c 'A') (<= c 'F')) (+ 10 (- (cast c : i64) (cast 'A' : i64)))]
      [else 0])))

(define (compiler-object-layout-u8-at [text : (& text str)] [offset : i64]) : i64
  (cast (compiler-object-layout-string-ref text offset) : i64))

(define (compiler-object-layout-u16-at [text : (& text str)] [offset : i64]) : i64
  (+
    (compiler-object-layout-u8-at text offset)
    (shl (compiler-object-layout-u8-at text (+ offset 1)) 8)))

(define (compiler-object-layout-u32-at [text : (& text str)] [offset : i64]) : i64
  (+
    (compiler-object-layout-u16-at text offset)
    (shl (compiler-object-layout-u16-at text (+ offset 2)) 16)))

;; Both projections accept the same alphabet. It excludes quotes and backslashes,
;; so assembly can quote a validated name without additional escaping.
(define (compiler-object-layout-name-valid? [name : (& str)]) : bool
  (when (= (string.string-length name) 0) (return false))
  (for [i (iterator.range 0 (string.string-length name))]
    (let
      [c : char (string.string-ref name i)]
      (unless
        (or
          (and (>= c 'a') (<= c 'z'))
          (and (>= c 'A') (<= c 'Z'))
          (and (>= c '0') (<= c '9'))
          (= c '.')
          (= c '_')
          (= c '$')
          (= c '-'))
        (return false))))
  true)

(define (compiler-object-layout-valid-align? [align : i64]) : bool
  (and (> align 0) (= (bit-and align (- align 1)) 0)))