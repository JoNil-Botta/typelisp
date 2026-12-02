;# Unicode 17.0.0 comparison keys for native Git checkout.
;# The profile and byte-offset contract are in docs/git-checkout-unicode-key.md.
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.git_checkout_unicode17 as unicode)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.vector)

;: Caller budgets for source bytes, decomposed mapped scalars, and key bytes.
(defstruct Limits
  (max-input-bytes i64)
  (max-intermediate-scalars i64)
  (max-output-bytes i64))

;: UTF-8 failure, scalar rejection, or a size or budget failure.
(defenum KeyErrorKind
  (InvalidUtf8 utf8.DecodeError)
  (Noncharacter)
  (Unassigned)
  (InputLimit)
  (IntermediateLimit)
  (OutputLimit)
  (SizeOverflow))

;: Failure kind and byte offset into the original component.
(defstruct KeyError
  (kind KeyErrorKind)
  (offset i64))

;: Owned comparison key or structured failure.
(defenum KeyResult
  (:must-use)
  (Key String)
  (Error KeyError))

(clone.gen-clone KeyResult)

;: Internal decomposed scalar, its combining class, and its source byte offset.
(defstruct Entry
  (origin i64)
  (admission-index i64)
  (scalar u32)
  (ccc u8))

(import (vector.vector Entry core) as entries)

;: Internal result of admitting one step of an expansion.
(defenum AppendResult
  (:must-use)
  (Appended)
  (Rejected KeyError))

;: Internal byte ceiling that leaves room for alignment and the String NUL.
(define storage-byte-limit : i64
  0x7ffffffffffff000)

;: Internal element ceiling derived from the size of one intermediate entry.
(define scalar-storage-limit : i64
  (/ storage-byte-limit (comptime (size-of (type Entry)))))

;: Internal check for one addition. Callers keep used within both bounds.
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

;: Internal insertion of a decomposed scalar with bounded geometric growth.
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
          (cond
            [(= capacity 0)
              (if (< ceiling 16)
                ceiling
                16)]
            [(> capacity (/ ceiling 2)) ceiling]
            [else (* capacity 2)])]
        [larger : entries.Vec (entries.with-capacity next)]
        (for [index (iterator.range 0 count)]
          (entries.push-ref!
            (&mut larger)
            (array-ref (entries.slots items) index)))
        (set! (deref items) larger)))
    (entries.push-ref!
      items
      (Entry
        origin
        count
        (cast cp : u32)
        (cast (unicode.combining-class cp) : u8)))
    (Appended)))

;: Internal depth-first canonical expansion. The fixed stack covers Unicode 17
;: singleton and pair mappings and Hangul's three jamo.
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

;: Internal expansion of a source scalar through NFKC_CF and decomposition.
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

;: Internal stable counting sort of one run of nonzero combining classes.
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

;: Internal scan that reuses scratch storage for disordered runs. Each run is
;: visited a constant number of times, preserving input order within each CCC.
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

;: Internally order the decomposed stream, allocating scratch on first inversion.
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

;: Internal lookup of the canonical pair composition, including Hangul.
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

;: Internally compose and compact in place. The previous surviving class
;: blocks composition at equal or lower CCC.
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

;: Internal UTF-8 byte width of a validated scalar.
(define (utf8-width [cp : u32]) : i64
  (cond [(< cp 0x80) 1] [(< cp 0x800) 2] [(< cp 0x10000) 3] [else 4]))

;: Locate an excess in admission order. Only surviving entries contribute,
;: and a composite keeps the admission index and origin of its starter.
(define (output-error
  [items : (& (Slice Entry))]
  [admitted : i64]
  [limit : i64]) : KeyError
  (let
    [survivors : (__tl_dyn-array i64) (__tl_make-array i64 admitted)]
    [size : i64 0]
    (for [index (iterator.range 0 (length items))]
      (set!
        (array-ref survivors (array-ref items index).admission-index)
        (+ index 1)))
    (for [slot (iterator.range 0 admitted)]
      (let
        [index : i64 (- (array-ref survivors slot) 1)]
        (when
          (>= index 0)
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
              [(Appended) (set! size (+ size width))]
              [(Rejected err) (return err)])))))
    (io.panic "missing Unicode key output error")))

;: Encode the checked composed byte length in normalization order.
(define (encode-key [items : (& (Slice Entry))] [size : i64]) : KeyResult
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
    (Key (byte_buf.to-string out))))

;: Internal NFC and UTF-8 phase for the concatenated, decomposed mappings.
(define (finish-key!
  [items : (&mut (Slice Entry))]
  [limit : i64]
  [admission : AppendResult]) : KeyResult
  (canonical-order! items)
  (let
    [count : i64 (compose! items)]
    [size : i64 0]
    (for [index (iterator.range 0 count)]
      ;; At most four bytes per entry, whose storage ceiling is stricter.
      (set! size (+ size (utf8-width (array-ref items index).scalar))))
    (when
      (> size limit)
      (return
        (Error (output-error (slice-view items 0 count) (length items) limit))))
    (match admission
      [(Appended) (encode-key (slice-view items 0 count) size)]
      [(Rejected err) (Error err)])))

;: Admit complete source scalars, leaving only the successful prefix on error.
(define (admit-input!
  [items : (&mut entries.Vec)]
  [text : (& str)]
  [limits : Limits]) : AppendResult
  (let
    [length : i64 (string.string-length text)]
    [input-end : i64
      (if (< length limits.max-input-bytes)
        length
        limits.max-input-bytes)]
    [offset : i64 0]
    (while (< offset input-end)
      (match (utf8.decode-prefix-at text offset input-end)
        [(utf8.Scalar scalar next)
          (let
            [cp : i64 (cast scalar.value : i64)]
            [before : i64 (entries.len items)]
            (match (unicode.status cp)
              [(unicode.Assigned) unit]
              [(unicode.Noncharacter)
                (return (Rejected (KeyError (Noncharacter) offset)))]
              [(unicode.Unassigned)
                (return (Rejected (KeyError (Unassigned) offset)))]
              [(unicode.InvalidScalar)
                (io.panic "decoded non-scalar in Unicode 17 key")])
            (match (append-folded!
              items
              cp
              offset
              limits.max-intermediate-scalars)
              [(Appended) (set! offset next)]
              [(Rejected err)
                (set! (deref items).len before)
                (return (Rejected err))]))]
        [(utf8.Error err)
          (match err.kind
            [(utf8.Truncated)
              (when
                (< input-end length)
                (return (Rejected (KeyError (InputLimit) offset))))]
            [_ unit])
          (return (Rejected (KeyError (InvalidUtf8 err) err.failure-offset)))]
        [(utf8.End) (io.panic "unexpected end in Unicode 17 key")]))
    (when (< offset length) (return (Rejected (KeyError (InputLimit) offset))))
    (Appended)))

;: Collect the admitted prefix and its stopping reason. Only an admitted leaf
;: needs an entry slot.
(define (collect-entries [text : (& str)] [limits : Limits]) : (Tuple
    entries.Vec
    AppendResult)
  (let
    [items : entries.Vec (entries.Vec (entries.allocate-slots 0) 0)]
    [admission : AppendResult (admit-input! (&mut items) text limits)]
    (tuple items admission)))

;: Normalize the admitted prefix and resolve its output budget.
(define (build-key [text : (& str)] [limits : Limits]) : KeyResult
  (let
    [prefix (collect-entries text limits)]
    [items : entries.Vec (tuple-ref prefix 0)]
    (finish-key!
      (entries.view-mut (&mut items))
      limits.max-output-bytes
      (tuple-ref prefix 1))))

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