;# Canonical native-link v1 reader. It checks the complete tree before
;# retaining any input-sized allocation.
(import native_link_manifest_binary as binary)
(import native_link_manifest_wire as wire)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as bytes)
(import stdlib.byte_buf_core as buf)
(import stdlib.iterator)

(defenum DecodeResult
  (Decoded wire.Value)
  (DecodeFailed binary.Error))

(define (take!
  [_data : (& b (__tl_dyn-array u8))]
  [s : (&mut s binary.Scan)]
  [end : i64]
  [count : i64]) : i64
  (let
    [start : i64 s.offset]
    (when
      s.ok
      (if (not (bytes.range-present? end start count))
        (binary.fail! s (binary.Truncated) start)
        (begin
          (set! s.offset (+ start count))
          (binary.charge! s count 0))))
    start))

(define (u32!
  [data : (& b (__tl_dyn-array u8))]
  [s : (&mut s binary.Scan)]
  [end : i64]) : i64
  (let
    [at : i64 (take! data s end 4)]
    (if s.ok
      (le.read-u32 data at)
      0)))

(define (u64!
  [data : (& b (__tl_dyn-array u8))]
  [s : (&mut s binary.Scan)]
  [end : i64]) : i64
  (let
    [at : i64 (take! data s end 8)]
    (if s.ok
      (le.read-u64 data at)
      0)))

(define (read-string
  [data : (& b (__tl_dyn-array u8))]
  [at : i64]
  [count : i64]) : String
  (let
    [out : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity count)]
    (buf.byte-buf-builder-append-array-range (&mut out) data at count)
    (buf.byte-buf-builder-to-string (& out))))

(define (span-less?
  [data : (& b (__tl_dyn-array u8))]
  [a : i64]
  [an : i64]
  [b : i64]
  [bn : i64]) : bool
  (let
    [i : i64 0]
    (while (and (< i an) (< i bn))
      (let
        [x : u8 (array-ref data (+ a i))]
        [y : u8 (array-ref data (+ b i))]
        (when (< x y) (return true))
        (when (> x y) (return false)))
      (set! i (+ i 1)))
    (< an bn)))

(define (parse-node
  [data : (& b (__tl_dyn-array u8))]
  [s : (&mut s binary.Scan)]
  [end : i64]
  [depth : i64]
  [build : bool]) : wire.Value
  (when (not s.ok) (return (wire.Null)))
  (when
    (> depth s.limits.max-depth)
    (binary.fail! s (binary.DepthLimit) s.offset)
    (return (wire.Null)))
  (when
    (>= s.nodes s.limits.max-nodes)
    (binary.fail! s (binary.NodeLimit) s.offset)
    (return (wire.Null)))
  (set! s.nodes (+ s.nodes 1))
  (binary.charge! s 1 4096)
  (let
    [tag-at : i64 (take! data s end 1)]
    [tag : i64
      (if s.ok
        (cast (array-ref data tag-at) : i64)
        -1)]
    [length : i64 (u64! data s end)]
    [start : i64 s.offset]
    (when (not s.ok) (return (wire.Null)))
    (when
      (not (bytes.range-present? end start length))
      (binary.fail! s (binary.BadLength) tag-at)
      (return (wire.Null)))
    (let
      [stop : i64 (+ start length)]
      [result : wire.Value
        (match tag
          [0
            (when (!= length 0) (binary.fail! s (binary.BadLength) tag-at))
            (wire.Null)]
          [1
            (if (!= length 1)
              (begin
                (binary.fail! s (binary.BadLength) tag-at)
                (wire.Null))
              (let
                [at : i64 (take! data s stop 1)]
                [value : i64 (cast (array-ref data at) : i64)]
                (when (> value 1) (binary.fail! s (binary.BadBoolean) at))
                (wire.Boolean (= value 1))))]
          [2
            (if (!= length 8)
              (begin
                (binary.fail! s (binary.BadLength) tag-at)
                (wire.Null))
              (let
                [number : i64 (u64! data s stop)]
                (when (>= number 0) (binary.fail! s (binary.BadInteger) start))
                (wire.Signed number)))]
          [3
            (if (!= length 8)
              (begin
                (binary.fail! s (binary.BadLength) tag-at)
                (wire.Null))
              (wire.Unsigned (cast (u64! data s stop) : u64)))]
          [4
            (binary.string-charge! s length)
            (take! data s stop length)
            (if (and build s.ok)
              (wire.ByteString (read-string data start length))
              (wire.Null))]
          [5
            (let
              [count : i64 (u32! data s stop)]
              (when
                (> count (- s.limits.max-nodes s.nodes))
                (binary.fail! s (binary.NodeLimit) start))
              (binary.charge! s count (* count 64))
              (let
                [items : (__tl_dyn-array wire.Value)
                  (__tl_make-array
                    wire.Value
                    (if (and build s.ok)
                      count
                      0))]
                [i : i64 0]
                (while (and s.ok (< i count))
                  (let
                    [item : wire.Value
                      (parse-node data s stop (+ depth 1) build)]
                    (when build (set! (array-ref items i) item)))
                  (set! i (+ i 1)))
                (if build
                  (wire.Sequence (box (wire.ValueSeq items count)))
                  (wire.Null))))]
          [6
            (let
              [count : i64 (u32! data s stop)]
              (when
                (> count s.limits.max-record-fields)
                (binary.fail! s (binary.FieldLimit) start))
              (when
                (> count (- s.limits.max-nodes s.nodes))
                (binary.fail! s (binary.NodeLimit) start))
              (binary.charge! s count (* count 96))
              (let
                [items : (__tl_dyn-array wire.Field)
                  (__tl_make-array
                    wire.Field
                    (if (and build s.ok)
                      count
                      0))]
                [i : i64 0]
                [previous-at : i64 0]
                [previous-length : i64 0]
                (while (and s.ok (< i count))
                  (let
                    [key-length : i64 (u32! data s stop)]
                    [key-at : i64 (take! data s stop key-length)]
                    (binary.string-charge! s key-length)
                    (when
                      (and s.ok (> i 0))
                      (binary.charge! s (+ previous-length key-length) 0)
                      (when
                        (and
                          s.ok
                          (not
                            (span-less?
                              data
                              previous-at
                              previous-length
                              key-at
                              key-length)))
                        (binary.fail! s (binary.BadKeyOrder) key-at)))
                    (set! previous-at key-at)
                    (set! previous-length key-length)
                    (let
                      [item : wire.Value
                        (parse-node data s stop (+ depth 1) build)]
                      (when
                        (and build s.ok)
                        (set!
                          (array-ref items i)
                          (wire.Field (read-string data key-at key-length) item)))))
                  (set! i (+ i 1)))
                (if build
                  (wire.Record (box (wire.FieldSeq items count)))
                  (wire.Null))))]
          [_
            (binary.fail! s (binary.BadTag) tag-at)
            (wire.Null)])]
      (when
        (and s.ok (!= s.offset stop))
        (binary.fail! s (binary.TrailingBytes) s.offset))
      result)))

(define (decode
  [data : (& b (__tl_dyn-array u8))]
  [kind : binary.DocumentKind]
  [limits : (& l binary.Limits)]) : DecodeResult
  (when
    (not (binary.valid-limits? limits))
    (return (DecodeFailed (binary.Error (binary.InvalidLimit) 0))))
  (let
    [n : i64 (array-length data)]
    [s : binary.Scan (binary.new-scan limits)]
    (when
      (> n limits.max-bytes)
      (return (DecodeFailed (binary.Error (binary.ByteLimit) 0))))
    (when (< n 32) (return (DecodeFailed (binary.Error (binary.Truncated) n))))
    (for [i (iterator.range 0 12)]
      (when
        (!= (array-ref data i) (binary.domain-byte i))
        (return (DecodeFailed (binary.Error (binary.BadDomain) i)))))
    (when
      (!= (le.read-u16 data 12) 1)
      (return (DecodeFailed (binary.Error (binary.BadVersion) 12))))
    (when
      (!= (le.read-u16 data 14) (binary.kind-number kind))
      (return (DecodeFailed (binary.Error (binary.BadDocumentKind) 14))))
    (when
      (!= (le.read-u64 data 16) (- n 32))
      (return (DecodeFailed (binary.Error (binary.BadLength) 16))))
    (let
      [expected : i64 (le.read-u64 data 24)]
      (when
        (or (< expected 1) (> expected limits.max-nodes))
        (return (DecodeFailed (binary.Error (binary.NodeLimit) 24))))
      (set! s.offset 32)
      (parse-node data (&mut s) n 0 false)
      (when
        (and s.ok (!= s.offset n))
        (binary.fail! (&mut s) (binary.TrailingBytes) s.offset))
      (when
        (and s.ok (!= s.nodes expected))
        (binary.fail! (&mut s) (binary.BadLength) 24))
      (when (not s.ok) (return (DecodeFailed s.error)))
      ;; Reserve the second pass's work before any input-sized construction.
      (binary.charge! (&mut s) s.work 0)
      (when (not s.ok) (return (DecodeFailed s.error)))
      ;; The second pass has identical limits and immutable input. It constructs
      ;; only the tree whose full byte/element/depth/allocation budget passed.
      (let
        [build : binary.Scan (binary.new-scan limits)]
        (set! build.offset 32)
        (let
          [value : wire.Value (parse-node data (&mut build) n 0 true)]
          (if build.ok
            (Decoded value)
            (DecodeFailed build.error)))))))