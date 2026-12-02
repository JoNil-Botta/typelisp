;# Unicode 17.0.0 comparison keys for native Git checkout.
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.git_checkout_unicode17 as unicode)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.vector)

(defstruct Limits
  (max-input-bytes i64)
  (max-intermediate-scalars i64)
  (max-output-bytes i64))

(defenum KeyErrorKind
  (InvalidUtf8 utf8.DecodeError)
  (Noncharacter)
  (Unassigned)
  (InputLimit)
  (IntermediateLimit)
  (OutputLimit)
  (SizeOverflow))

(defstruct KeyError
  (kind KeyErrorKind)
  (offset i64))

(defenum KeyResult
  (:must-use)
  (Key String)
  (Error KeyError))

(clone.gen-clone KeyResult)

(defstruct Entry
  (origin i64)
  (scalar u32)
  (ccc u8))

(import (vector.vector Entry core) as entries)

(defenum AppendResult
  (:must-use)
  (Appended)
  (Rejected KeyError))

;; Leave room for allocator alignment and the trailing String NUL. Limits
;; above these ceilings still admit small inputs. Only actual sizes are checked.
(define storage-byte-limit : i64
  0x7ffffffffffff000)
(define scalar-storage-limit : i64
  (/ storage-byte-limit (comptime (size-of (type Entry)))))

;; Both callers maintain 0 <= used <= limit and used <= ceiling.
(define (admit-size
  [used : i64]
  [width : i64]
  [limit : i64]
  [ceiling : i64]
  [budget-kind : KeyErrorKind]
  [origin : i64]) : AppendResult
  (cond
    [(> width (- limit used)) (Rejected (KeyError budget-kind origin))]
    [(> width (- ceiling used)) (Rejected (KeyError (SizeOverflow) origin))]
    [else (Appended)]))

(define (append-leaf!
  [items : (&mut entries.Vec)]
  [cp : i64]
  [origin : i64]
  [limit : i64]) : AppendResult
  (let
    [count : i64 (entries.len items)]
    [capacity : i64 (entries.capacity items)]
    (match (admit-size
      count
      1
      limit
      scalar-storage-limit
      (IntermediateLimit)
      origin)
      [(Appended) unit]
      [(Rejected err) (return (Rejected err))])
    (when
      (= count capacity)
      (let
        [ceiling : i64
          (if (< limit scalar-storage-limit)
            limit
            scalar-storage-limit)]
        [next : i64
          (if (> capacity (/ ceiling 2))
            ceiling
            (* capacity 2))]
        [larger : entries.Vec (entries.with-capacity next)]
        (for [index (iterator.range 0 count)]
          (entries.push-ref!
            (&mut larger)
            (array-ref (entries.slots items) index)))
        (set! (deref items) larger)))
    (entries.push-ref!
      items
      (Entry origin (cast cp : u32) (cast (unicode.combining-class cp) : u8)))
    (Appended)))

;; Depth-first expansion. Unicode 17 uses singleton and pair canonical
;; mappings. The fixed pending stack also accommodates Hangul's three jamo.
(define (append-canonical!
  [items : (&mut entries.Vec)]
  [cp : i64]
  [origin : i64]
  [limit : i64]) : AppendResult
  (let
    [pending : (Array i64 32) (make-array i64 32)]
    [count : i64 1]
    (set! (array-ref pending 0) cp)
    (while (> count 0)
      (set! count (- count 1))
      (let
        [value : i64 (array-ref pending count)]
        [syllable : i64 (- value unicode.hangul-s-base)]
        (if (and (>= syllable 0) (< syllable unicode.hangul-s-count))
          (let
            [tail : i64 (% syllable unicode.hangul-t-count)]
            ;; Hangul jamo have no canonical decomposition.
            (match (append-leaf!
              items
              (+ unicode.hangul-l-base (/ syllable unicode.hangul-n-count))
              origin
              limit)
              [(Appended) unit]
              [(Rejected err) (return (Rejected err))])
            (match (append-leaf!
              items
              (+
                unicode.hangul-v-base
                (% (/ syllable unicode.hangul-t-count) unicode.hangul-v-count))
              origin
              limit)
              [(Appended) unit]
              [(Rejected err) (return (Rejected err))])
            (when
              (> tail 0)
              (match (append-leaf!
                items
                (+ unicode.hangul-t-base tail)
                origin
                limit)
                [(Appended) unit]
                [(Rejected err) (return (Rejected err))])))
          (match (unicode.decomposition value)
            [(unicode.Identity)
              (match (append-leaf! items value origin limit)
                [(Appended) unit]
                [(Rejected err) (return (Rejected err))])]
            [(unicode.Mapped span)
              (let
                [width : i64 (cast span.length : i64)]
                (when
                  (> width (- (length pending) count))
                  (io.panic
                    "Unicode 17 canonical decomposition exceeds pending stack"))
                (for [index (iterator.range 0 width)]
                  (set!
                    (array-ref pending (+ count index))
                    (unicode.span-at span (- (- width 1) index))))
                (set! count (+ count width)))]
            [_ (io.panic "invalid Unicode 17 canonical decomposition")]))))
    (Appended)))

(define (append-folded!
  [items : (&mut entries.Vec)]
  [cp : i64]
  [origin : i64]
  [limit : i64]) : AppendResult
  (match (unicode.nfkc-casefold cp)
    [(unicode.Identity) (append-canonical! items cp origin limit)]
    [(unicode.Empty) (Appended)]
    [(unicode.Mapped span)
      (for [index (iterator.range 0 (cast span.length : i64))]
        (match (append-canonical!
          items
          (unicode.span-at span index)
          origin
          limit)
          [(Appended) unit]
          [(Rejected err) (return (Rejected err))]))
      (Appended)]
    [(unicode.InvalidMapping) (io.panic "invalid Unicode 17 casefold mapping")]))

(define (order-run!
  [items : (&mut (Slice Entry))]
  [scratch : (&mut (Slice Entry))]) : unit
  (let
    [next : (Array i64 256) (make-array i64 256)]
    [start : i64 0]
    (for [index (iterator.range 0 (length items))]
      (let
        [item : Entry (array-ref items index)]
        [ccc : i64 (cast item.ccc : i64)]
        (set! (array-ref next ccc) (+ (array-ref next ccc) 1))))
    (for [ccc (iterator.range 1 256)]
      (let
        [count : i64 (array-ref next ccc)]
        (set! (array-ref next ccc) start)
        (set! start (+ start count))))
    (for [index (iterator.range 0 (length items))]
      (let
        [item : Entry (array-ref items index)]
        [ccc : i64 (cast item.ccc : i64)]
        [slot : i64 (array-ref next ccc)]
        (set! (array-ref scratch slot) item)
        (set! (array-ref next ccc) (+ slot 1))))
    (for [index (iterator.range 0 (length items))]
      (set! (array-ref items index) (array-ref scratch index)))))

;; Each run is visited a constant number of times. Reuse scratch storage for
;; disordered runs. The 256 buckets preserve the input order within each CCC.
(define (order-from! [items : (&mut (Slice Entry))] [start : i64]) : unit
  (with-arena
    reorder
    (let
      [scratch (entries.allocate-slots (- (length items) start))]
      [index : i64 start]
      (while (< index (length items))
        (let
          [first : i64 index]
          [previous : u8 0]
          [disordered : bool false]
          (while (and
            (< index (length items))
            (!= (array-ref items index).ccc 0))
            (let
              [ccc : u8 (array-ref items index).ccc]
              (when (< ccc previous) (set! disordered true))
              (set! previous ccc))
            (set! index (+ index 1)))
          (when
            disordered
            (let
              [count : i64 (- index first)]
              (order-run!
                (slice-mut-view items first count)
                (slice-mut-view scratch 0 count))))
          (when (< index (length items)) (set! index (+ index 1))))))))

(define (canonical-order! [items : (&mut (Slice Entry))]) : unit
  (let
    [start : i64 0]
    [previous : u8 0]
    (for [index (iterator.range 0 (length items))]
      (let
        [ccc : u8 (array-ref items index).ccc]
        (if (= ccc 0)
          (set! start (+ index 1))
          (when (< ccc previous) (order-from! items start) (return unit)))
        (set! previous ccc)))))

(define (compose-pair [first : i64] [second : i64]) : i64
  (let
    [lead : i64 (- first unicode.hangul-l-base)]
    [vowel : i64 (- second unicode.hangul-v-base)]
    [syllable : i64 (- first unicode.hangul-s-base)]
    [tail : i64 (- second unicode.hangul-t-base)]
    (cond
      [(and
          (>= lead 0)
          (< lead unicode.hangul-l-count)
          (>= vowel 0)
          (< vowel unicode.hangul-v-count))
        (+
          unicode.hangul-s-base
          (* lead unicode.hangul-n-count)
          (* vowel unicode.hangul-t-count))]
      [(and
          (>= syllable 0)
          (< syllable unicode.hangul-s-count)
          (= (% syllable unicode.hangul-t-count) 0)
          (> tail 0)
          (< tail unicode.hangul-t-count))
        (+ first tail)]
      [else (unicode.composition first second)])))

;; Compact the composed prefix in place. The previous surviving class blocks
;; composition at equal or lower CCC. A consumed entry cannot block a pair.
(define (compose! [items : (&mut (Slice Entry))]) : i64
  (let
    [count : i64 0]
    [starter : i64 -1]
    [previous : u8 0]
    (for [index (iterator.range 0 (length items))]
      (let
        [item : Entry (array-ref items index)]
        [cp : i64 (cast item.scalar : i64)]
        [composite : i64
          (if (and (>= starter 0) (or (= previous 0) (< previous item.ccc)))
            (compose-pair (cast (array-ref items starter).scalar : i64) cp)
            0)]
        (if (> composite 0)
          (set! (array-ref items starter).scalar (cast composite : u32))
          (begin
            (when (= item.ccc 0) (set! starter count))
            (set! (array-ref items count) item)
            (set! count (+ count 1))
            (set! previous item.ccc)))))
    count))

(define (utf8-width [cp : u32]) : i64
  (cond [(< cp 0x80) 1] [(< cp 0x800) 2] [(< cp 0x10000) 3] [else 4]))

(define (encode-key [items : (& (Slice Entry))] [limit : i64]) : KeyResult
  (let
    [size : i64 0]
    (for [index (iterator.range 0 (length items))]
      (let
        [item : Entry (array-ref items index)]
        [width : i64 (utf8-width item.scalar)]
        (match (admit-size
          size
          width
          limit
          storage-byte-limit
          (OutputLimit)
          item.origin)
          [(Appended) unit]
          [(Rejected err) (return (Error err))])
        (set! size (+ size width))))
    (when (= size 0) (return (Key "")))
    (let
      [out : byte_buf.ByteBuf (byte_buf.with-capacity size)]
      [offset : i64 0]
      (set! out.len size)
      (for [index (iterator.range 0 (length items))]
        (match (utf8.encode
          (utf8.UnicodeScalar (array-ref items index).scalar)
          (byte_buf.bytes-mut-slice-view
            (byte_buf.as-mut-bytes (&mut out))
            offset
            (- size offset)))
          [(utf8.EncodedBytes written) (set! offset (+ offset written))]
          [_ (io.panic "Unicode 17 key failed checked UTF-8 encoding")]))
      (Key (byte_buf.to-string out)))))

(define (finish-key! [items : (&mut (Slice Entry))] [limit : i64]) : KeyResult
  (canonical-order! items)
  (let
    [count : i64 (compose! items)]
    (encode-key (slice-view items 0 count) limit)))

(define (build-key [text : (& str)] [limits : Limits]) : KeyResult
  (let
    [length : i64 (string.string-length text)]
    [input-end : i64
      (if (< length limits.max-input-bytes)
        length
        limits.max-input-bytes)]
    [initial : i64
      (if (< limits.max-intermediate-scalars 16)
        limits.max-intermediate-scalars
        16)]
    [items : entries.Vec (entries.with-capacity initial)]
    [offset : i64 0]
    (while (< offset input-end)
      (match (utf8.decode-prefix-at text offset input-end)
        [(utf8.Scalar scalar next)
          (let
            [cp : i64 (cast scalar.value : i64)]
            (match (unicode.status cp)
              [(unicode.Assigned) unit]
              [(unicode.Noncharacter)
                (return (Error (KeyError (Noncharacter) offset)))]
              [(unicode.Unassigned)
                (return (Error (KeyError (Unassigned) offset)))]
              [(unicode.InvalidScalar)
                (io.panic "decoded non-scalar in Unicode 17 key")])
            (match (append-folded!
              (&mut items)
              cp
              offset
              limits.max-intermediate-scalars)
              [(Appended) (set! offset next)]
              [(Rejected err) (return (Error err))]))]
        [(utf8.Error err)
          (match err.kind
            [(utf8.Truncated)
              (when
                (< input-end length)
                (return (Error (KeyError (InputLimit) offset))))]
            [_ unit])
          (return (Error (KeyError (InvalidUtf8 err) err.failure-offset)))]
        [(utf8.End) (io.panic "unexpected end in Unicode 17 key")]))
    (when (< offset length) (return (Error (KeyError (InputLimit) offset))))
    (finish-key! (entries.view-mut (&mut items)) limits.max-output-bytes)))

;: Build an owned comparison key from borrowed UTF-8. Retain the original
;: bytes separately for materialization. Negative limits return SizeOverflow.
(define (key [text : (& str)] [limits : Limits]) : KeyResult
  (when
    (or
      (< limits.max-input-bytes 0)
      (< limits.max-intermediate-scalars 0)
      (< limits.max-output-bytes 0))
    (return (Error (KeyError (SizeOverflow) 0))))
  (with-scratch (build-key text limits)))