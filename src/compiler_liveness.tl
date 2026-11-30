;; compiler_liveness.tl - Self-hosted CompilerIrFunction liveness analysis.
;;
;; This module keeps the selfhost liveness pass deterministic while storing
;; integer live sets as compact bitsets keyed by dense IR variable ids. Do not
;; replace CompilerLiveI64Set with the general `(set i64)` family without a
;; compiler-path benchmark: opt2 self-compile is sensitive to liveness set
;; iteration and copy costs.
(import stdlib.iterator)
(import stdlib.runtime)
(import compiler_ir_types as ir)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as live_label_map)
(import stdlib.vector)
(import (vector.vector i64 core) as live_ids)
(import compiler_owned_view as owned_view)

;; Ownership-aware read view for compiler pass state. The pass treats these
;; aggregate values as persistent snapshots while mutating their backing dense
;; arrays in place, so read sites must not consume the snapshot owner.
(defmacro (compiler-live-shared-view [place : Expr]) : Expr
  `(owned_view.compiler-owned-shared-view ,place))

(defmacro (compiler-live-array-element-shared-view
  [items : Expr]
  [index : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-offset (__tl_array-data ,items) ,index))))

(defstruct CompilerLiveI64Set
  (words (__tl_dyn-array i64)))

(define (clone-compiler-live-i64-set [value : (& value CompilerLiveI64Set)]) : CompilerLiveI64Set
  (let
    [count : i64 (array-length value.words)]
    [dst : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref dst index) (array-ref value.words index)))
    (CompilerLiveI64Set dst)))

(defenum CompilerLiveLabelSet
  (Nil)
  ;; Successor labels in deterministic head-first order. The logical head is
  ;; the end of the dense prefix, which makes tail views allocation-free.
  (Dense (__tl_dyn-array i64) i64))

(define (compiler-live-label-set-ref
  [set : (& CompilerLiveLabelSet)]
  [index : i64]) : i64
  (match set
    [(Nil) -1]
    [(Dense items len) (array-ref items (- (- len 1) index))]))

(define (compiler-live-label-set-tail [set : CompilerLiveLabelSet]) : CompilerLiveLabelSet
  (match set
    [(Nil) Nil]
    [(Dense items len)
      (if (<= len 1)
        Nil
        (Dense items (- len 1)))]))

(define (compiler-live-label-set-cons
  [value : i64]
  [set : CompilerLiveLabelSet]) : CompilerLiveLabelSet
  (match set
    [(Nil)
      (let
        [items : (__tl_dyn-array i64) (__tl_make-array i64 4)]
        (set! (array-ref items 0) value)
        (Dense items 1))]
    [(Dense items len)
      (if (< len (array-length items))
        (begin
          (set! (array-ref items len) value)
          (Dense items (+ len 1)))
        (let
          [capacity : i64
            (if (< len 4)
              4
              (* len 2))]
          [bigger : (__tl_dyn-array i64) (__tl_make-array i64 capacity)]
          (for [index (iterator.range 0 len)]
            (set! (array-ref bigger index) (array-ref items index)))
          (set! (array-ref bigger len) value)
          (Dense bigger (+ len 1))))]))

(defstruct CompilerLiveIndexVec
  (items (__tl_dyn-array i64)))

(defstruct CompilerLiveInstrSetVec
  (items (__tl_dyn-array CompilerLiveI64Set)))

(defstruct CompilerLiveBlock
  (label i64)
  (uses CompilerLiveI64Set)
  (defs CompilerLiveI64Set)
  (live-in CompilerLiveI64Set)
  (live-out CompilerLiveI64Set)
  (successors CompilerLiveLabelSet)
  (instr-after CompilerLiveInstrSetVec)
  (ir-instrs ir.CompilerIrInstrSeq)
  (word-count i64)
  (edge-precise? bool)
  (instr-after-filled? bool)
  (uses-start i64)
  (defs-start i64)
  (live-in-start i64)
  (live-out-start i64))

(defstruct CompilerLiveRange
  (start i64)
  (count i64))

(defstruct CompilerLiveBlockGraph
  (ids live_label_map.Map)
  (blocks (__tl_dyn-array CompilerLiveBlock))
  (successors (__tl_dyn-array CompilerLiveIndexVec))
  (predecessors (__tl_dyn-array CompilerLiveIndexVec)))

;; First possible nonzero word of each block operand set. The block builder
;; records these during its existing operand walk.
(defstruct CompilerLiveTransferStarts
  (uses i64)
  (defs i64))

(defstruct CompilerLiveFunctionGraphBuild
  (seq ir.CompilerIrBlockSeq)
  (graph CompilerLiveBlockGraph)
  (starts (__tl_dyn-array CompilerLiveTransferStarts)))

(defenum CompilerFunctionLiveness
  ;; label -> block index, and the blocks.
  (Liveness live_label_map.Map (__tl_dyn-array CompilerLiveBlock)))

(defenum CompilerLiveMaybeBlock
  (No)
  (Some CompilerLiveBlock))

(defenum CompilerLiveMaybeInstr
  (No)
  (Some ir.CompilerIrInstr))

(defstruct CompilerLiveUseDef
  (uses CompilerLiveI64Set)
  (defs CompilerLiveI64Set))

(define (compiler-live-instr-set-vec-empty) : CompilerLiveInstrSetVec
  (CompilerLiveInstrSetVec (__tl_make-array CompilerLiveI64Set 0)))

(unsafe
  (extern (live-runtime-copy-bytes!
    [dst : (MutPtr u8)]
    [src : (Ptr u8)]
    [count : i64]) : unit (:symbol "tl_memcpy")))

;; Word count at which a bulk `tl_memcpy` beats copying a live-set word range
;; one i64 at a time.
;;
;; The scalar arm is the load/store/index/compare/branch body the backend emits
;; for a dense word walk, five or six instructions per word. `tl_memcpy` costs
;; thirteen instructions of direction/overlap dispatch plus one `rep movsq` step
;; per eight bytes, and reaching it costs the argument moves and the `call`.
;; That is roughly `5n` against `18 + n`, which crosses just above four words.
;;
;; The scalar arm is not vestigial: about half of all live-set copies are three
;; words or fewer, so they keep the cheap arm while the long tail -- which is
;; where nearly all the words are -- takes the bulk copy.
(define (compiler-live-set-bulk-copy-words) : i64
  5)

(define (compiler-live-set-word-bits) : i64
  32)

(define (compiler-live-set-word-shift) : i64
  5)

(define (compiler-live-set-word-mask) : i64
  31)

(define (compiler-live-set-min [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

(define (compiler-live-set-max [a : i64] [b : i64]) : i64
  (if (> a b)
    a
    b))

(define (compiler-live-set-word-index [value : i64]) : i64
  (shr value (compiler-live-set-word-shift)))

(define (compiler-live-set-bit-index [value : i64]) : i64
  (bit-and value (compiler-live-set-word-mask)))

(define (compiler-live-set-bit-mask [value : i64]) : i64
  (shl 1 (compiler-live-set-bit-index value)))

;; Every empty set is the same value: the word array has length zero, so no
;; index is in range and nothing can ever be written into it. Handing out one
;; shared instance is therefore indistinguishable from allocating a fresh one,
;; and it removes an allocation from a function called throughout liveness.
(define compiler-live-set-empty-value : (__tl_dyn-array CompilerLiveI64Set)
  (__tl_make-array (CompilerLiveI64Set (__tl_make-array i64 0))))

(define (compiler-live-set-empty-shared-view) : CompilerLiveI64Set
  (unsafe
    (ptr-read
      (ptr-cast
        (__tl_array-data compiler-live-set-empty-value)
        : (Ptr CompilerLiveI64Set)))))

(define (compiler-live-set-empty) : CompilerLiveI64Set
  (compiler-live-set-empty-shared-view))

(define (compiler-live-set-word-count [set : (& set CompilerLiveI64Set)]) : i64
  (array-length set.words))

;; There is no bounds-checked "word at this index, or 0 when the set is too
;; short" helper: every word read either proves its index in range and uses
;; `-bounded` / `-at-data`, or spells the short-set arm out where the array's
;; own length is already loaded.
;;
;; Callers must prove `0 <= word-index < compiler-live-set-word-count set`.
(define (compiler-live-set-word-at-bounded
  [set : (& set CompilerLiveI64Set)]
  [word-index : i64]) : i64
  (unsafe
    (ptr-read (ptr-offset (__tl_array-data set.words) word-index))))

;; The backing pointer `compiler-live-set-word-at-bounded` reloads on every
;; call: the set handle, the array handle behind it, and the data pointer behind
;; that are three dependent loads a walk repeats per word. A walk that reads
;; many words takes the pointer once with this and indexes it with
;; `compiler-live-set-word-at-data`. Heap allocation is a bump into the active
;; arena and nothing is ever moved or freed under a live value, so the pointer
;; stays valid for as long as the set does -- including across calls that
;; allocate, as long as they do not write to this set.
(define (compiler-live-set-word-data [set : (& CompilerLiveI64Set)]) : (MutPtr
    i64)
  (unsafe
    (__tl_array-data set.words)))

;; Same word `compiler-live-set-word-at-bounded` returns for this index, read
;; through a pointer the caller hoisted with `compiler-live-set-word-data`.
;; Callers must prove `0 <= word-index < compiler-live-set-word-count set`.
(define (compiler-live-set-word-at-data
  [data : (MutPtr i64)]
  [word-index : i64]) : i64
  (unsafe
    (ptr-read (ptr-offset data word-index))))

;; Copy `src[index, count)` into the same range of `dst`. Both callers below
;; allocate `dst` fresh at a length that covers `count` and never pass a `count`
;; past the end of `src`, so `dst` and `src` are always distinct arrays and the
;; range is in bounds for both. The backing pointers are therefore read once and
;; indexed directly instead of re-reading and re-testing both lengths per word.
;; Once the range is wide enough to pay for the call (see
;; `compiler-live-set-bulk-copy-words`) `tl_memcpy` moves it eight bytes per
;; instruction instead. Distinct arrays means the ranges cannot overlap, so the
;; forward bulk copy sees exactly what the ascending word walk saw.
(define (compiler-live-set-copy-words-into
  [dst : (& (__tl_dyn-array i64))]
  [src : (& (__tl_dyn-array i64))]
  [index : i64]
  [count : i64]) : unit
  (let
    [words : i64 (- count index)]
    (if (<= words 0)
      unit
      (let
        [src-data : (MutPtr i64)
          (unsafe
            (__tl_array-data
              (owned_view.compiler-owned-reference-shared-view src)))]
        [dst-data : (MutPtr i64)
          (unsafe
            (__tl_array-data
              (owned_view.compiler-owned-reference-shared-view dst)))]
        (if (< words (compiler-live-set-bulk-copy-words))
          (for [at (iterator.range index count)]
            (unsafe
              (ptr-write!
                (ptr-offset dst-data at)
                (ptr-read (ptr-offset src-data at)))))
          (unsafe
            (live-runtime-copy-bytes!
              (ptr-cast (ptr-offset dst-data index) : (MutPtr u8))
              (ptr-cast (ptr-offset src-data index) : (Ptr u8))
              (* words 8))))))))

(define (compiler-live-set-copy-with-capacity
  [set : CompilerLiveI64Set]
  [capacity : i64]) : (__tl_dyn-array i64)
  (let
    [words : (__tl_dyn-array i64) set.words]
    [old-capacity : i64 (array-length words)]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 capacity)]
    [copy-count : i64 (compiler-live-set-min old-capacity capacity)]
    (compiler-live-set-copy-words-into (& out) (& words) 0 copy-count)
    out))

(define (compiler-live-set-trim-length
  [words : (& words (__tl_dyn-array i64))]
  [count : i64]) : i64
  (let
    [i : i64 count]
    (when
      (and (>= count 4) (= (array-ref words (- count 1)) 0))
      (while (>= i 4)
        (when
          (not
            (=
              0
              (bit-or
                (bit-or (array-ref words (- i 1)) (array-ref words (- i 2)))
                (bit-or (array-ref words (- i 3)) (array-ref words (- i 4))))))
          (break))
        (-= i 4)))
    (while (and (> i 0) (= (array-ref words (- i 1)) 0))
      (-= i 1))
    i))

(define (compiler-live-set-from-words-trimmed
  [words : (__tl_dyn-array i64)]
  [count : i64]) : CompilerLiveI64Set
  (let
    [n : i64 (compiler-live-set-trim-length words count)]
    (if (<= n 0)
      (compiler-live-set-empty)
      (if (= n (array-length words))
        (CompilerLiveI64Set words)
        (let
          [out : (__tl_dyn-array i64) (__tl_make-array i64 n)]
          (compiler-live-set-copy-words-into (& out) (& words) 0 n)
          (CompilerLiveI64Set out))))))

;; Membership is the hottest liveness primitive, spread over many
;; register-allocator and backend sites, so the word read is spelled out here
;; instead of going through a bounds-checked helper call: that would cost this
;; caller a call/ret and an argument move, a `word-index < 0` test that the
;; `value < 0` guard above already decides (a non-negative value cannot shift
;; right into a negative index), and -- because the mask has to survive the
;; call -- a callee-saved register plus the frame to save and restore it in. An
;; out-of-range index still answers false.
;;
;; The RANGE test runs before the mask is built: many calls answer false without
;; reading a word, and `compiler-live-set-bit-mask` is a `shl` by a computed
;; amount that carries the two range checks the shift itself needs. Deciding the
;; cheap, always-needed comparison first lets those calls skip the whole
;; sequence.
(define (compiler-live-set-contains?
  [set : (& set CompilerLiveI64Set)]
  [value : i64]) : bool
  (if (< value 0)
    false
    (let
      [words : (__tl_dyn-array i64) set.words]
      [word-index : i64 (compiler-live-set-word-index value)]
      (if (>= word-index (array-length words))
        false
        (not
          (=
            (bit-and
              (unsafe
                (ptr-read (ptr-offset (__tl_array-data words) word-index)))
              (compiler-live-set-bit-mask value))
            0))))))

;; The word read is spelled out rather than routed through a bounds-checked
;; helper, as in `compiler-live-set-contains?`: the call would reload the word
;; array handle that `compiler-live-set-word-count` has already loaded one line
;; above, on the hot path of the liveness walk. Taking `words` once serves the
;; count, the range test and the read. No `word-index >= 0` test is needed:
;; `value` is non-negative on this arm and `compiler-live-set-word-index` is a
;; right shift, so a negative index cannot arise here. The capacity `max` is
;; spelled inline because it is a real out-of-line call and this one sits on
;; the hot path.
(define (compiler-live-set-insert [set : CompilerLiveI64Set] [value : i64]) : CompilerLiveI64Set
  (if (< value 0)
    set
    (let
      [words : (__tl_dyn-array i64) (compiler-live-shared-view set.words)]
      [word-count : i64 (array-length words)]
      [word-index : i64 (compiler-live-set-word-index value)]
      [mask : i64 (compiler-live-set-bit-mask value)]
      [capacity : i64
        (if (< word-count (+ word-index 1))
          (+ word-index 1)
          word-count)]
      [old-bits : i64
        (if (< word-index word-count)
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data words) word-index)))
          0)]
      (if (not (= (bit-and old-bits mask) 0))
        set
        (let
          [out : (__tl_dyn-array i64)
            (compiler-live-set-copy-with-capacity set capacity)]
          (set! (array-ref out word-index) (bit-or old-bits mask))
          (CompilerLiveI64Set out))))))

(define (compiler-live-set-union
  [left : CompilerLiveI64Set]
  [right : CompilerLiveI64Set]) : CompilerLiveI64Set
  (let
    [left-words : (__tl_dyn-array i64) (compiler-live-shared-view left.words)]
    [right-words : (__tl_dyn-array i64) (compiler-live-shared-view right.words)]
    [left-count : i64 (array-length left-words)]
    [right-count : i64 (array-length right-words)]
    (if (= right-count 0)
      left
      (if (= left-count 0)
        right
        (let
          ;; Both inputs are trimmed, so a longer right operand necessarily
          ;; contributes a set bit. Otherwise scan only until the first bit
          ;; missing from left. Fixpoint iterations commonly find no change;
          ;; avoid allocating and filling a throwaway immutable copy for them.
          [probe : i64 0]
          [changed : bool (> right-count left-count)]
          (while (and (not changed) (< probe right-count))
            (let
              [left-bits : i64
                (unsafe
                  (ptr-read (ptr-offset (__tl_array-data left-words) probe)))]
              [right-bits : i64
                (unsafe
                  (ptr-read (ptr-offset (__tl_array-data right-words) probe)))]
              (if (not (= (bit-and right-bits (bit-xor left-bits -1)) 0))
                (set! changed true)
                unit)
              (+= probe 1)))
          (if changed
            (let
              [count : i64
                (if (< left-count right-count)
                  right-count
                  left-count)]
              [common-count : i64
                (if (< left-count right-count)
                  left-count
                  right-count)]
              [out : (__tl_dyn-array i64) (__tl_make-array i64 count)]
              [left-data : (MutPtr i64)
                (unsafe
                  (__tl_array-data left-words))]
              [right-data : (MutPtr i64)
                (unsafe
                  (__tl_array-data right-words))]
              [out-data : (MutPtr i64)
                (unsafe
                  (ptr-cast (__tl_array-data out) : (MutPtr i64)))]
              [index : i64 0]
              ;; The loop bounds prove every raw access. Split the common
              ;; prefix from the longer operand's tail so the hot loop has
              ;; no per-word length branches or destination bounds checks.
              (while (< index common-count)
                (unsafe
                  (ptr-write!
                    (ptr-offset out-data index)
                    (bit-or
                      (ptr-read (ptr-offset left-data index))
                      (ptr-read (ptr-offset right-data index)))))
                (+= index 1))
              (if (< left-count right-count)
                (while (< index count)
                  (unsafe
                    (ptr-write!
                      (ptr-offset out-data index)
                      (ptr-read (ptr-offset right-data index))))
                  (+= index 1))
                (while (< index count)
                  (unsafe
                    (ptr-write!
                      (ptr-offset out-data index)
                      (ptr-read (ptr-offset left-data index))))
                  (+= index 1)))
              ;; The longer input's final word is nonzero because every
              ;; CompilerLiveI64Set is canonical, so union cannot introduce
              ;; a trailing zero word.
              (CompilerLiveI64Set out))
            left))))))

(define (compiler-live-set-minus
  [left : CompilerLiveI64Set]
  [right : CompilerLiveI64Set]) : CompilerLiveI64Set
  (let
    [left-words : (__tl_dyn-array i64) (compiler-live-shared-view left.words)]
    [right-words : (__tl_dyn-array i64) (compiler-live-shared-view right.words)]
    [count : i64 (array-length left-words)]
    [right-count : i64 (array-length right-words)]
    [probe-count : i64 (compiler-live-set-min count right-count)]
    [probe : i64 0]
    [changed : bool false]
    ;; Prove the sets intersect before allocating the immutable result.
    (while (and (not changed) (< probe probe-count))
      (let
        [left-bits : i64
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data left-words) probe)))]
        [right-bits : i64
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data right-words) probe)))]
        (if (not (= (bit-and left-bits right-bits) 0))
          (set! changed true)
          unit)
        (+= probe 1)))
    (if changed
      (let
        [out : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        (for [index (iterator.range 0 count)]
          (let
            [left-bits : i64
              (unsafe
                (ptr-read (ptr-offset (__tl_array-data left-words) index)))]
            [right-bits : i64
              (if (< index right-count)
                (unsafe
                  (ptr-read (ptr-offset (__tl_array-data right-words) index)))
                0)]
            (set!
              (array-ref out index)
              (bit-and left-bits (bit-xor right-bits -1)))))
        (compiler-live-set-from-words-trimmed out count))
      left)))

;; Both arrays' handles, lengths and backing pointers are taken once here and
;; the reads are spelled out, as in `compiler-live-set-contains?`, rather than
;; reloading the set handle, the array handle and the data pointer per word. A
;; set narrower than `count` reads 0 for its trailing words, which is what a
;; missing word means.
;;
;; The range proof is local: `index` starts at 0 and only ever increments, and
;; each read is guarded against that array's OWN length, so no caller contract
;; is involved. The pointers cannot go stale either -- the loop body contains
;; no calls at all, so nothing in it can allocate.
(define (compiler-live-set-eq?
  [left : CompilerLiveI64Set]
  [right : CompilerLiveI64Set]) : bool
  (let
    [left-words : (__tl_dyn-array i64) (compiler-live-shared-view left.words)]
    [right-words : (__tl_dyn-array i64) (compiler-live-shared-view right.words)]
    [left-count : i64 (array-length left-words)]
    [right-count : i64 (array-length right-words)]
    [count : i64
      (if (< left-count right-count)
        right-count
        left-count)]
    [left-data : (MutPtr i64)
      (unsafe
        (__tl_array-data left-words))]
    [right-data : (MutPtr i64)
      (unsafe
        (__tl_array-data right-words))]
    [index : i64 0]
    [same : bool true]
    (while (and same (< index count))
      (let
        [left-bits : i64
          (if (< index left-count)
            (unsafe
              (ptr-read (ptr-offset left-data index)))
            0)]
        [right-bits : i64
          (if (< index right-count)
            (unsafe
              (ptr-read (ptr-offset right-data index)))
            0)]
        (if (= left-bits right-bits)
          (+= index 1)
          (set! same false))))
    same))

;; Mutable liveness scratch keeps the changing dataflow facts in one
;; function-sized word row. CompilerLiveI64Set remains the canonical stored
;; representation: scratch is copied and trimmed only when a block fact or
;; instruction point must outlive the current walk.
(define (compiler-live-scratch-clear-range!
  [data : (MutPtr i64)]
  [start : i64]
  [end : i64]) : unit
  (if (>= (- end start) (compiler-live-set-bulk-copy-words))
    (unsafe
      (runtime.mem-fill8
        (ptr-cast (ptr-offset data start) : (MutPtr u8))
        (- end start)
        0))
    (for [index (iterator.range start end)]
      (unsafe
        (ptr-write! (ptr-offset data index) 0)))))

(define (compiler-live-scratch-clear! [words : (& (__tl_dyn-array i64))]) : unit
  (let
    [data : (MutPtr i64)
      (unsafe
        (__tl_array-data
          (owned_view.compiler-owned-reference-shared-view words)))]
    (compiler-live-scratch-clear-range! data 0 (array-length words))))

(define (compiler-live-scratch-copy-set!
  [words : (& (__tl_dyn-array i64))]
  [set : (& set CompilerLiveI64Set)]) : i64
  (let
    [dst : (MutPtr i64)
      (unsafe
        (__tl_array-data
          (owned_view.compiler-owned-reference-shared-view words)))]
    [src-count : i64 (array-length set.words)]
    [count : i64 (array-length words)]
    (compiler-live-set-copy-words-into words (& set.words) 0 src-count)
    (compiler-live-scratch-clear-range! dst src-count count)
    src-count))

(define (compiler-live-scratch-union-set!
  [words : (__tl_dyn-array i64)]
  [active-count : i64]
  [set : CompilerLiveI64Set]) : i64
  (let
    [dst : (MutPtr i64)
      (unsafe
        (__tl_array-data words))]
    [src-words : (__tl_dyn-array i64) set.words]
    [src : (MutPtr i64)
      (unsafe
        (__tl_array-data src-words))]
    [count : i64 (array-length src-words)]
    (for [index (iterator.range 0 count)]
      (unsafe
        (ptr-write!
          (ptr-offset dst index)
          (bit-or
            (ptr-read (ptr-offset dst index))
            (ptr-read (ptr-offset src index))))))
    (compiler-live-set-max active-count count)))

(define (compiler-live-scratch-union-set-from!
  [dst : (MutPtr i64)]
  [active-count : i64]
  [set : (& set CompilerLiveI64Set)]
  [start : i64]) : i64
  (let
    [src : (MutPtr i64) (compiler-live-set-word-data set)]
    [count : i64 (compiler-live-set-word-count set)]
    (for [index (iterator.range start count)]
      (unsafe
        (ptr-write!
          (ptr-offset dst index)
          (bit-or
            (ptr-read (ptr-offset dst index))
            (ptr-read (ptr-offset src index))))))
    (compiler-live-set-max active-count count)))

;; The def only clears a bit inside the active prefix. Only uses can extend
;; that prefix, and words above it stay zero.
(define (compiler-live-scratch-step-ids!
  [words : (&mut words (__tl_dyn-array i64))]
  [active-count : i64]
  [ids : (& ids (__tl_dyn-array i64))]
  [id-count : i64]
  [def-var : i64]) : i64
  (let
    [count : i64 active-count]
    (when
      (>= def-var 0)
      (let
        [word : i64 (compiler-live-set-word-index def-var)]
        (when
          (< word active-count)
          (set!
            (array-ref words word)
            (bit-and
              (array-ref words word)
              (bit-xor (compiler-live-set-bit-mask def-var) -1))))))
    (for [index (iterator.range 0 id-count)]
      (let
        [var : i64 (array-ref ids index)]
        [word : i64 (compiler-live-set-word-index var)]
        (set! count (compiler-live-set-max count (+ word 1)))
        (set!
          (array-ref words word)
          (bit-or (array-ref words word) (compiler-live-set-bit-mask var)))))
    (compiler-live-set-trim-length words count)))

(define (compiler-live-scratch-step-from!
  [words : (& (__tl_dyn-array i64))]
  [active-count : i64]
  [uses : (& uses CompilerLiveI64Set)]
  [defs : (& defs CompilerLiveI64Set)]
  [starts : CompilerLiveTransferStarts]) : i64
  (let
    [dst : (MutPtr i64)
      (unsafe
        (__tl_array-data
          (owned_view.compiler-owned-reference-shared-view words)))]
    [use-data : (MutPtr i64) (compiler-live-set-word-data uses)]
    [def-data : (MutPtr i64) (compiler-live-set-word-data defs)]
    [use-count : i64 (compiler-live-set-word-count uses)]
    [def-limit : i64
      (compiler-live-set-min active-count (compiler-live-set-word-count defs))]
    (for [index (iterator.range starts.defs def-limit)]
      (let
        [bits : i64 (compiler-live-set-word-at-data def-data index)]
        (unless
          (= bits 0)
          (unsafe
            (let
              [word : (MutPtr i64) (ptr-offset dst index)]
              (ptr-write! word (bit-and (ptr-read word) (bit-xor bits -1))))))))
    (for [index (iterator.range starts.uses use-count)]
      (let
        [bits : i64 (compiler-live-set-word-at-data use-data index)]
        (unless
          (= bits 0)
          (unsafe
            (let
              [word : (MutPtr i64) (ptr-offset dst index)]
              (ptr-write! word (bit-or (ptr-read word) bits)))))))
    (compiler-live-set-trim-length
      words
      (compiler-live-set-max use-count active-count))))

(define (compiler-live-scratch-step!
  [words : (& (__tl_dyn-array i64))]
  [active-count : i64]
  [uses : (& CompilerLiveI64Set)]
  [defs : (& CompilerLiveI64Set)]) : i64
  (compiler-live-scratch-step-from!
    words
    active-count
    uses
    defs
    (CompilerLiveTransferStarts 0 0)))

(define (compiler-live-scratch-eq-set?
  [words : (__tl_dyn-array i64)]
  [active-count : i64]
  [set : CompilerLiveI64Set]) : bool
  (compiler-live-scratch-eq-set-from?
    (unsafe
      (__tl_array-data words))
    active-count
    (& set)
    0))

(define (compiler-live-scratch-eq-set-from?
  [data : (MutPtr i64)]
  [active-count : i64]
  [set : (& set CompilerLiveI64Set)]
  [start : i64]) : bool
  (let
    [set-count : i64 (compiler-live-set-word-count set)]
    (if (!= active-count set-count)
      false
      (let
        [set-data : (MutPtr i64) (compiler-live-set-word-data set)]
        [index : i64 start]
        [same : bool true]
        (while (and same (< index active-count))
          (if (=
            (unsafe
              (ptr-read (ptr-offset data index)))
            (unsafe
              (ptr-read (ptr-offset set-data index))))
            unit
            (set! same false))
          (+= index 1))
        same))))

(define (compiler-live-scratch-freeze-range
  [words : (& (__tl_dyn-array i64))]
  [start : i64]
  [active-count : i64]) : CompilerLiveI64Set
  (let
    [count : i64 (compiler-live-set-trim-length words active-count)]
    (if (<= count 0)
      (compiler-live-set-empty)
      (let
        [out : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        [copy-words : i64 (- count start)]
        (if (<= copy-words 0)
          unit
          (if (< copy-words (compiler-live-set-bulk-copy-words))
            (for [at (iterator.range start count)]
              (set! (array-ref out at) (array-ref words at)))
            (compiler-live-set-copy-words-into (& out) words start count)))
        (CompilerLiveI64Set out)))))

(define (compiler-live-scratch-freeze-trimmed
  [words : (& (__tl_dyn-array i64))]
  [count : i64]) : CompilerLiveI64Set
  (if (<= count 0)
    (compiler-live-set-empty)
    (let
      [out : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      (if (< count (compiler-live-set-bulk-copy-words))
        (for [at (iterator.range 0 count)]
          (set! (array-ref out at) (array-ref words at)))
        (compiler-live-set-copy-words-into (& out) words 0 count))
      (CompilerLiveI64Set out))))

(define (compiler-live-scratch-freeze
  [words : (& (__tl_dyn-array i64))]
  [active-count : i64]) : CompilerLiveI64Set
  (compiler-live-scratch-freeze-range words 0 active-count))

(define (compiler-live-var-word-count [vars : i64]) : i64
  (if (<= vars 0)
    0
    (+ (compiler-live-set-word-index (- vars 1)) 1)))

(define (compiler-live-set-word-count-bits [bits : i64] [bit : i64]) : i64
  (if (>= bit (compiler-live-set-word-bits))
    0
    (let
      [x0 : i64
        (bit-and
          (if (> bit 0)
            (shr bits bit)
            bits)
          0xffffffff)]
      [x1 : i64 (- x0 (bit-and (shr x0 1) 0x55555555))]
      [x2 : i64 (+ (bit-and x1 0x33333333) (bit-and (shr x1 2) 0x33333333))]
      [x3 : i64 (bit-and (+ x2 (shr x2 4)) 0x0f0f0f0f)]
      (bit-and (shr (* x3 0x01010101) 24) 63))))

(define (compiler-live-set-count [set : (& set CompilerLiveI64Set)]) : i64
  (let
    [count : i64 0]
    [word-count : i64 (compiler-live-set-word-count set)]
    (for [index (iterator.range 0 word-count)]
      (+=
        count
        (compiler-live-set-word-count-bits
          (compiler-live-set-word-at-bounded set index)
          0)))
    count))

(define (compiler-live-set-builder-insert!
  [words : (&mut words (__tl_dyn-array i64))]
  [value : i64]) : unit
  (if (< value 0)
    unit
    (let
      [word-index : i64 (compiler-live-set-word-index value)]
      [old-bits : i64 (array-ref words word-index)]
      (set!
        (array-ref words word-index)
        (bit-or old-bits (compiler-live-set-bit-mask value))))))

(define (compiler-live-set-builder [max-value : i64]) : (__tl_dyn-array i64)
  (__tl_make-array
    i64
    (if (< max-value 0)
      0
      (+ (compiler-live-set-word-index max-value) 1))))

(define (compiler-live-set1 [a : i64]) : CompilerLiveI64Set
  (let
    [words : (__tl_dyn-array i64) (compiler-live-set-builder a)]
    (compiler-live-set-builder-insert! (&mut words) a)
    (CompilerLiveI64Set words)))

(define (compiler-live-label-set-contains?
  [set : (& CompilerLiveLabelSet)]
  [value : i64]) : bool
  (match set
    [(Nil) false]
    [(Dense items len)
      (let
        [i : i64 0]
        (while (< i len)
          (when (= (array-ref items i) value) (return true))
          (+= i 1))
        false)]))

(define (compiler-live-label-set-insert
  [set : CompilerLiveLabelSet]
  [value : i64]) : CompilerLiveLabelSet
  (if (compiler-live-label-set-contains? (& set) value)
    set
    (compiler-live-label-set-cons value set)))

(define (compiler-live-label-set-count [set : (& CompilerLiveLabelSet)]) : i64
  (match set
    [(Nil) 0]
    [(Dense _ len) len]))

(define (compiler-live-value-vars [value : (& ir.CompilerIrValue)]) : CompilerLiveI64Set
  (match value
    [(Var id) (compiler-live-set1 id)]
    [_ (compiler-live-set-empty)]))

(define (compiler-live-value-vars-into
  [set : CompilerLiveI64Set]
  [value : (& ir.CompilerIrValue)]) : CompilerLiveI64Set
  (match value
    [(Var id) (compiler-live-set-insert set id)]
    [_ set]))

(define (compiler-live-values2-vars
  [a : (& ir.CompilerIrValue)]
  [b : (& ir.CompilerIrValue)]) : CompilerLiveI64Set
  (compiler-live-value-vars-into (compiler-live-value-vars b) a))

(define (compiler-live-call-args-array-vars
  [values : (& (__tl_dyn-array ir.CompilerIrValue))]
  [index : i64]) : CompilerLiveI64Set
  (if (>=
    index
    (array-length (owned_view.compiler-owned-reference-shared-view values)))
    (compiler-live-set-empty)
    (compiler-live-value-vars-into
      (compiler-live-call-args-array-vars values (+ index 1))
      (& (array-ref values index)))))

(define (compiler-live-call-args-vars [args : (& ir.CompilerIrCallArgs)]) : CompilerLiveI64Set
  (match args
    [(Nil) (compiler-live-set-empty)]
    [(One value) (compiler-live-value-vars (& value))]
    [(Two a b) (compiler-live-values2-vars (& a) (& b))]
    [(or (Array values) (Sret values _))
      (compiler-live-call-args-array-vars (& values) 0)]))

(define (compiler-live-spmd-call-args-seq-vars
  [seq : (& ir.CompilerIrSpmdCallArgSeq)]
  [index : i64]) : CompilerLiveI64Set
  (if (>= index seq.len)
    (compiler-live-set-empty)
    (match (compiler-live-array-element-shared-view seq.slots index)
      [(Arg _ value _)
        (compiler-live-value-vars-into
          (compiler-live-spmd-call-args-seq-vars seq (+ index 1))
          (& value))])))

(define (compiler-live-spmd-call-args-vars
  [args : (& ir.CompilerIrSpmdCallArgSeq)]) : CompilerLiveI64Set
  (compiler-live-spmd-call-args-seq-vars args 0))

(define (compiler-live-switch-case-successors
  [set : CompilerLiveLabelSet]
  [cases : (& ir.CompilerIrSwitchCaseSeq)]) : CompilerLiveLabelSet
  (let
    [out : CompilerLiveLabelSet set]
    (for [index (iterator.range 0 cases.len)]
      (match (ir.compiler-ir-switch-case-seq-borrow cases index)
        [(Case _ label) (set! out (compiler-live-label-set-insert out label))]))
    out))

;; The vars `instr` reads: its uses, Pack words and phi inputs included, and
;; AddrOf's storage var.
(define (compiler-live-instr-uses [instr : (& instr ir.CompilerIrInstr)]) : CompilerLiveI64Set
  (match instr
    [(AddrOf _ src _storage-words) (compiler-live-set1 src)]
    [_
      (let
        [short : ir.CompilerIrShortVarUses
          (ir.compiler-ir-instr-short-var-uses instr)]
        (if short.fits?
          (compiler-live-set-insert
            (compiler-live-set-insert (compiler-live-set-empty) short.first)
            short.second)
          (let
            [ids : ir.CompilerIrIdList (ir.compiler-ir-id-list-new)]
            [set : CompilerLiveI64Set (compiler-live-set-empty)]
            (ir.compiler-ir-instr-use-var-ids-into! instr (&mut ids))
            (for [id (& ids)]
              (set! set (compiler-live-set-insert set (deref id))))
            set)))]))

;; ---------------------------------------------------------------------------
;; Direct per-instruction var-id extraction.
;;
;; An instruction names one def and (almost always) one to three uses, but
;; CompilerLiveI64Set is keyed by ABSOLUTE var id: `(compiler-live-set1 v)`
;; allocates `v / 32 + 1` words to carry a single bit, and every consumer then
;; scans those words to recover the id the instruction constructor already
;; holds. The set is the right shape for BLOCK facts (live-in/out are genuinely
;; dense and get unioned/subtracted), but for the per-instruction step the
;; allocation and the word scan are both pure overhead.
;;
;; These entry points hand the ids over directly:
;;   * `ir.compiler-ir-instr-dst` -- the single defined var, or -1.
;;   * `compiler-live-instr-use-ids-into!` -- the DISTINCT used var ids written
;;     into a caller-owned scratch array, or -1 when they do not fit.
;; Both mirror `compiler-live-instr-defs` / `-uses`: same operands, same
;; de-duplication, so `{ids} == set` element-wise. Order is operand order rather
;; than the set's ascending id order, so a consumer that needs ascending order
;; keeps the bitset.
;; ---------------------------------------------------------------------------
;; Append `id` to `out[0..n)` unless it is already there (the bitset de-dups,
;; so `x = x + x` must yield one id, not two). Negative ids are dropped exactly
;; as compiler-live-set-builder-insert! drops them. Returns the new count, or
;; -1 once the ids no longer fit; -1 is sticky so an overflow survives the rest
;; of the walk and the caller falls back to the bitset.
(define (compiler-live-use-ids-push!
  [out : (&mut out (__tl_dyn-array i64))]
  [n : i64]
  [id : i64]) : i64
  (if (< n 0)
    -1
    (if (< id 0)
      n
      (let
        [index : i64 0]
        [found : bool false]
        (while (and (< index n) (not found))
          (if (= (array-ref out index) id)
            (set! found true)
            unit)
          (+= index 1))
        (if found
          n
          (if (>= n (array-length out))
            -1
            (begin
              (set! (array-ref out n) id)
              (+ n 1))))))))

(define (compiler-live-use-ids-push-pair!
  [out : (&mut out (__tl_dyn-array i64))]
  [first : i64]
  [second : i64]) : i64
  (let
    [cap : i64 (array-length out)]
    (if (>= first 0)
      (if (< cap 1)
        -1
        (begin
          (set! (array-ref out 0) first)
          (if (and (>= second 0) (!= second first))
            (if (< cap 2)
              -1
              (begin
                (set! (array-ref out 1) second)
                2))
            1)))
      (if (>= second 0)
        (if (< cap 1)
          -1
          (begin
            (set! (array-ref out 0) second)
            1))
        0))))

(define (compiler-live-use-ids-call-args-into!
  [args : (& ir.CompilerIrCallArgs)]
  [out : (&mut out (__tl_dyn-array i64))]) : i64
  (let
    [cap : i64 (array-length out)]
    (match args
      [(Nil) 0]
      [(One value)
        (match value
          [(Var id)
            (if (< id 0)
              0
              (if (< cap 1)
                -1
                (begin
                  (set! (array-ref out 0) id)
                  1)))]
          [_ 0])]
      [(Two a b)
        (match a
          [(Var id-a)
            (if (>= id-a 0)
              (if (< cap 1)
                -1
                (begin
                  (set! (array-ref out 0) id-a)
                  (match b
                    [(Var id-b)
                      (if (and (>= id-b 0) (!= id-b id-a))
                        (if (< cap 2)
                          -1
                          (begin
                            (set! (array-ref out 1) id-b)
                            2))
                        1)]
                    [_ 1])))
              (match b
                [(Var id-b)
                  (if (< id-b 0)
                    0
                    (if (< cap 1)
                      -1
                      (begin
                        (set! (array-ref out 0) id-b)
                        1)))]
                [_ 0]))]
          [_
            (match b
              [(Var id-b)
                (if (< id-b 0)
                  0
                  (if (< cap 1)
                    -1
                    (begin
                      (set! (array-ref out 0) id-b)
                      1)))]
              [_ 0])])]
      [(or (Array values) (Sret values _))
        (let
          [count : i64 (array-length values)]
          [n : i64 0]
          (for [index (iterator.range 0 count)]
            (match (& (array-ref values index))
              [(Var id)
                (set! n (compiler-live-use-ids-push! out n id))
                (when (< n 0) (return -1))]
              [_ unit]))
          n)])))

;; Write the distinct used var ids of `instr` into `out`, returning the count,
;; or -1 when its uses do not fit (caller falls back to compiler-live-instr-uses).
;; Decodes all common 0/1/2-operand IR instructions directly to avoid calling
;; `compiler-ir-instr-short-var-uses` (sret struct) across modules.
(define (compiler-live-instr-use-ids-into!
  [instr : (& ir.CompilerIrInstr)]
  [out : (&mut out (__tl_dyn-array i64))]) : i64
  (let
    [cap : i64 (array-length out)]
    (match instr
      [(or (Alloc _ _) (Jump _) (LaneId _ _ _) (EntryArgc _) (EntryArgv _)
           (EntryEnvp _))
        0]
      [(AddrOf _ src _storage-words)
        (if (< src 0)
          0
          (if (< cap 1)
            -1
            (begin
              (set! (array-ref out 0) src)
              1)))]
      [(or (Mov _ src _) (Cast _ src _ _) (UnOp _ _ src _) (Word _ src _ _)
           (Store _ src _) (Bitcast _ src _ _) (Splat _ src _ _) (Xgetbv _ src)
           (Load _ src _) (Branch src _ _) (Switch src _ _ _)
           (TotalEnumSwitch src _ _ _ _) (TotalEnumBranch src _ _)
           (VectorReduce _ _ src _ _) (MaskNot _ src _) (MaskReduce _ _ src _))
        (match src
          [(Var id)
            (if (< id 0)
              0
              (if (< cap 1)
                -1
                (begin
                  (set! (array-ref out 0) id)
                  1)))]
          [_ 0])]
      [(or (BinOp _ _ a b _) (Gep _ a b _) (StorePtr a b _) (StoreOwned a b _)
           (VectorLoad _ a b _ _) (BoundsCheck a b _) (TailMask _ a b _)
           (CpuId _ a b _) (CopyBytes a b _) (MaskBinOp _ _ a b _))
        (match a
          [(Var id-a)
            (if (>= id-a 0)
              (if (< cap 1)
                -1
                (begin
                  (set! (array-ref out 0) id-a)
                  (match b
                    [(Var id-b)
                      (if (and (>= id-b 0) (!= id-b id-a))
                        (if (< cap 2)
                          -1
                          (begin
                            (set! (array-ref out 1) id-b)
                            2))
                        1)]
                    [_ 1])))
              (match b
                [(Var id-b)
                  (if (< id-b 0)
                    0
                    (if (< cap 1)
                      -1
                      (begin
                        (set! (array-ref out 0) id-b)
                        1)))]
                [_ 0]))]
          [_
            (match b
              [(Var id-b)
                (if (< id-b 0)
                  0
                  (if (< cap 1)
                    -1
                    (begin
                      (set! (array-ref out 0) id-b)
                      1)))]
              [_ 0])])]
      [(Return maybe-value)
        (match maybe-value
          [(Some value)
            (match value
              [(Var id)
                (if (< id 0)
                  0
                  (if (< cap 1)
                    -1
                    (begin
                      (set! (array-ref out 0) id)
                      1)))]
              [_ 0])]
          [(No) 0])]
      [(or (Call _ _ args _) (TailCall _ args _) (Syscall _ args))
        (compiler-live-use-ids-call-args-into! (& args) out)]
      [(Pack _ words _)
        (let
          [count : i64 words.len]
          [n : i64 0]
          (for [index (iterator.range 0 count)]
            (match (& (array-ref words.slots index))
              [(Var id)
                (set! n (compiler-live-use-ids-push! out n id))
                (when (< n 0) (return -1))]
              [_ unit]))
          n)]
      [(Phi _ inputs _)
        (let
          [start : i64 inputs.start]
          [end : i64 (+ start inputs.len)]
          [n : i64 0]
          (for [index (iterator.range start end)]
            (match (& (array-ref inputs.slots index).value)
              [(Var id)
                (set! n (compiler-live-use-ids-push! out n id))
                (when (< n 0) (return -1))]
              [_ unit]))
          n)]
      [_
        (let
          [ids : ir.CompilerIrIdList
            (ir.CompilerIrIdList
              (owned_view.compiler-owned-reference-shared-view out)
              0)]
          [n : i64 0]
          (ir.compiler-ir-instr-use-var-ids-into! instr (&mut ids))
          (if (> ids.len cap)
            -1
            (begin
              (for [index (iterator.range 0 ids.len)]
                (set!
                  n
                  (compiler-live-use-ids-push! out n (array-ref out index))))
              n)))])))

;; Edge-precise counterpart of compiler-live-instr-use-ids-into!: a phi's inputs
;; are edge uses, so the phi point itself uses nothing.
(define (compiler-live-instr-use-ids-nophi-into!
  [instr : (& ir.CompilerIrInstr)]
  [out : (&mut out (__tl_dyn-array i64))]) : i64
  (match instr
    [(Phi _ _ _) 0]
    [_ (compiler-live-instr-use-ids-into! instr out)]))

;; One shared extraction buffer. Every consumer extracts the ids and consumes
;; them in the same leaf loop, and no such loop starts a second extraction, so a
;; single buffer serves all of them and no caller has to thread a scratch array
;; down the liveness / interval / ref-count call chains. Hold the ids only until
;; the next `compiler-live-instr-use-ids!` call.
;;
;; 64 slots covers the widest call/phi use lists in practice; a wider one simply
;; returns -1 and the caller takes the bitset path, so capacity is a throughput
;; choice, not a correctness one.
(define compiler-live-instr-ids-buffer : (__tl_dyn-array i64)
  (__tl_make-array i64 64))

;; The ids of the last extraction, for consumers in other modules: a view of the
;; shared buffer, spelled out because the stage0 bootstrap spelling of a place
;; view would borrow the global.
(define (compiler-live-instr-ids) : (__tl_dyn-array i64)
  (unsafe
    (ptr-read (ptr-addr-of compiler-live-instr-ids-buffer))))

(define (compiler-live-instr-use-ids! [instr : (& ir.CompilerIrInstr)]) : i64
  (compiler-live-instr-use-ids-into!
    instr
    (&mut compiler-live-instr-ids-buffer)))

(define (compiler-live-instr-use-ids-nophi! [instr : (& ir.CompilerIrInstr)]) : i64
  (compiler-live-instr-use-ids-nophi-into!
    instr
    (&mut compiler-live-instr-ids-buffer)))

;; Word count of a singleton set. A missing variable contributes no words.
(define (compiler-live-var-word-count-of [var : i64]) : i64
  (if (< var 0)
    0
    (+ (compiler-live-set-word-index var) 1)))

(define (compiler-live-instr-defs [instr : (& ir.CompilerIrInstr)]) : CompilerLiveI64Set
  (let
    [dst : i64 (ir.compiler-ir-instr-dst instr)]
    (if (< dst 0)
      (compiler-live-set-empty)
      (compiler-live-set1 dst))))

;; Id form of compiler-live-block-use-def-step!: `uses |= instr-uses & ~defs`
;; and `defs |= instr-defs`, applied one bit at a time.
;;
;; Equivalent to the word form because each use id is still tested against the
;; defs accumulated by EARLIER instructions (this instruction's def bit is set
;; only after every use has been considered), the def set holds at most one bit,
;; and setting a bit twice is idempotent, so an id list that repeats nothing --
;; `compiler-live-instr-use-ids-into!` de-duplicates -- writes exactly the bits
;; the OR of the two word arrays would have written.
(define (compiler-live-block-use-def-step-ids!
  [uses : (&mut uses (__tl_dyn-array i64))]
  [defs : (&mut defs (__tl_dyn-array i64))]
  [ids : (& ids (__tl_dyn-array i64))]
  [id-count : i64]
  [def-var : i64]
  [use-count : i64]
  [starts : (&mut CompilerLiveTransferStarts)]) : i64
  (let
    [touched : i64 use-count]
    (for [index (iterator.range 0 id-count)]
      (let
        [var : i64 (array-ref ids index)]
        [word : i64 (compiler-live-set-word-index var)]
        [mask : i64 (compiler-live-set-bit-mask var)]
        (when
          (= (bit-and (array-ref defs word) mask) 0)
          (set! (array-ref uses word) (bit-or (array-ref uses word) mask))
          (set! touched (compiler-live-set-max touched (+ word 1)))
          (set! starts.uses (compiler-live-set-min starts.uses word)))))
    (if (< def-var 0)
      unit
      (let
        [word : i64 (compiler-live-set-word-index def-var)]
        (set! starts.defs (compiler-live-set-min starts.defs word))
        (set!
          (array-ref defs word)
          (bit-or (array-ref defs word) (compiler-live-set-bit-mask def-var)))))
    touched))

(define (compiler-live-block-use-def-step!
  [uses : (& (__tl_dyn-array i64))]
  [defs : (& (__tl_dyn-array i64))]
  [instr-uses : (& instr-uses CompilerLiveI64Set)]
  [instr-defs : (& instr-defs CompilerLiveI64Set)]) : unit
  (let
    [use-data : (MutPtr i64)
      (unsafe
        (__tl_array-data (owned_view.compiler-owned-reference-shared-view uses)))]
    [def-data : (MutPtr i64)
      (unsafe
        (__tl_array-data (owned_view.compiler-owned-reference-shared-view defs)))]
    [instr-use-words : (__tl_dyn-array i64) instr-uses.words]
    [instr-def-words : (__tl_dyn-array i64) instr-defs.words]
    [instr-use-data : (MutPtr i64)
      (unsafe
        (__tl_array-data instr-use-words))]
    [instr-def-data : (MutPtr i64)
      (unsafe
        (__tl_array-data instr-def-words))]
    [instr-use-count : i64 (array-length instr-use-words)]
    [instr-def-count : i64 (array-length instr-def-words)]
    [count : i64 (compiler-live-set-max instr-use-count instr-def-count)]
    (for [index (iterator.range 0 count)]
      (let
        [instr-use-bits : i64
          (if (< index instr-use-count)
            (unsafe
              (ptr-read (ptr-offset instr-use-data index)))
            0)]
        [instr-def-bits : i64
          (if (< index instr-def-count)
            (unsafe
              (ptr-read (ptr-offset instr-def-data index)))
            0)]
        [old-def-bits : i64
          (unsafe
            (ptr-read (ptr-offset def-data index)))]
        (unsafe
          (ptr-write!
            (ptr-offset use-data index)
            (bit-or
              (ptr-read (ptr-offset use-data index))
              (bit-and instr-use-bits (bit-xor old-def-bits -1)))))
        (unsafe
          (ptr-write!
            (ptr-offset def-data index)
            (bit-or old-def-bits instr-def-bits)))))))

;; Leading phis read their inputs in PARALLEL on entry: each input is the value
;; its predecessor left, not a value another phi of this block just wrote. So a
;; phi input is upward-exposed even when an earlier phi of the same block
;; defines that var -- the lagged copy `a = phi [.., i]` beside
;; `i = phi [.., i + 1]` reads the PREVIOUS `i`, which must stay live around the
;; back edge. The scan below therefore records every leading phi's uses before
;; any leading phi's def. (Edge-precise mode reports no phi uses, so only the
;; conservative mode reads this.)
(define (compiler-live-leading-phi-count [instrs : ir.CompilerIrInstrSeq]) : i64
  (let
    [count : i64 (ir.compiler-ir-instr-seq-count instrs)]
    [index : i64 0]
    (while (< index count)
      (match (ir.compiler-ir-instr-seq-borrow instrs index)
        [(Phi _ _ _) (+= index 1)]
        [_ (return index)]))
    index))

(define (compiler-live-leading-phi-defs!
  [instrs : ir.CompilerIrInstrSeq]
  [phi-end : i64]
  [defs : (&mut defs (__tl_dyn-array i64))]
  [starts : (&mut CompilerLiveTransferStarts)]) : i64
  (let
    [word-count : i64 0]
    (for [index (iterator.range 0 phi-end)]
      (let
        [def-var : i64
          (let
            [instr (ir.compiler-ir-instr-seq-borrow instrs index)]
            (ir.compiler-ir-instr-dst instr))]
        (when
          (>= def-var 0)
          (let
            [word : i64 (compiler-live-set-word-index def-var)]
            (set! starts.defs (compiler-live-set-min starts.defs word))
            (set!
              (array-ref defs word)
              (bit-or
                (array-ref defs word)
                (compiler-live-set-bit-mask def-var)))
            (set!
              word-count
              (compiler-live-set-max
                word-count
                (compiler-live-var-word-count-of def-var)))))))
    word-count))

(define (compiler-live-block-use-def-seq-with-scratch
  [instrs : ir.CompilerIrInstrSeq]
  [uses : (__tl_dyn-array i64)]
  [defs : (__tl_dyn-array i64)]
  [edge-precise? : bool]
  [starts : (&mut CompilerLiveTransferStarts)]) : CompilerLiveUseDef
  (let
    [count : i64 (ir.compiler-ir-instr-seq-count instrs)]
    (if (= count 0)
      (CompilerLiveUseDef (compiler-live-set-empty) (compiler-live-set-empty))
      (let
        [phi-end : i64
          (match (ir.compiler-ir-instr-seq-borrow instrs 0)
            [(Phi _ _ _)
              (compiler-live-leading-phi-count
                (compiler-live-shared-view instrs))]
            [_ 0])]
        [ids : (__tl_dyn-array i64) (compiler-live-instr-ids)]
        [word-cap : i64 (array-length uses)]
        [use-data : (MutPtr i64)
          (unsafe
            (__tl_array-data uses))]
        [def-data : (MutPtr i64)
          (unsafe
            (__tl_array-data defs))]
        [ids-data : (MutPtr i64)
          (unsafe
            (__tl_array-data ids))]
        [use-count : i64 0]
        [def-count : i64 0]
        [start-uses : i64 starts.uses]
        [start-defs : i64 starts.defs]
        (for [index (iterator.range 0 count)]
          (let
            [instr (ir.compiler-ir-instr-seq-borrow instrs index)]
            [id-count : i64
              (if edge-precise?
                (compiler-live-instr-use-ids-nophi! (& instr))
                (compiler-live-instr-use-ids! (& instr)))]
            ;; A leading phi's def is recorded once every leading phi's uses are.
            [def-var : i64
              (if (< index phi-end)
                (- 0 1)
                (ir.compiler-ir-instr-dst instr))]
            (if (< id-count 0)
              ;; Wider than the extraction buffer: take the bitset path, which
              ;; has no width limit.
              (let
                [instr-uses : CompilerLiveI64Set
                  (if edge-precise?
                    (compiler-live-instr-uses-nophi (& instr))
                    (compiler-live-instr-uses instr))]
                [instr-defs : CompilerLiveI64Set
                  (if (< index phi-end)
                    (compiler-live-set-empty)
                    (compiler-live-instr-defs (& instr)))]
                (set! start-uses 0)
                (set! start-defs 0)
                (compiler-live-block-use-def-step!
                  (& uses)
                  (& defs)
                  instr-uses
                  instr-defs)
                (set!
                  use-count
                  (compiler-live-set-max
                    use-count
                    (compiler-live-set-word-count instr-uses)))
                (set!
                  def-count
                  (compiler-live-set-max
                    def-count
                    (compiler-live-set-word-count instr-defs))))
              (begin
                (for [ui (iterator.range 0 id-count)]
                  (let
                    [var : i64
                      (unsafe
                        (ptr-read (ptr-offset ids-data ui)))]
                    [word : i64 (compiler-live-set-word-index var)]
                    [mask : i64 (compiler-live-set-bit-mask var)]
                    (if (< word word-cap)
                      (when
                        (=
                          (bit-and
                            (unsafe
                              (ptr-read (ptr-offset def-data word)))
                            mask)
                          0)
                        (unsafe
                          (let
                            [up : (MutPtr i64) (ptr-offset use-data word)]
                            (ptr-write! up (bit-or (ptr-read up) mask))))
                        (when
                          (> (+ word 1) use-count)
                          (set! use-count (+ word 1)))
                        (when (< word start-uses) (set! start-uses word)))
                      (when
                        (= (bit-and (array-ref defs word) mask) 0)
                        (set!
                          (array-ref uses word)
                          (bit-or (array-ref uses word) mask))
                        (when
                          (> (+ word 1) use-count)
                          (set! use-count (+ word 1)))
                        (when (< word start-uses) (set! start-uses word))))))
                (when
                  (>= def-var 0)
                  (let
                    [word : i64 (compiler-live-set-word-index def-var)]
                    [mask : i64 (compiler-live-set-bit-mask def-var)]
                    (when (< word start-defs) (set! start-defs word))
                    (when (> (+ word 1) def-count) (set! def-count (+ word 1)))
                    (if (< word word-cap)
                      (unsafe
                        (let
                          [dp : (MutPtr i64) (ptr-offset def-data word)]
                          (ptr-write! dp (bit-or (ptr-read dp) mask))))
                      (set!
                        (array-ref defs word)
                        (bit-or (array-ref defs word) mask)))))))
            (when
              (= (+ index 1) phi-end)
              (set! starts.defs start-defs)
              (set!
                def-count
                (compiler-live-set-max
                  def-count
                  (compiler-live-leading-phi-defs!
                    (compiler-live-shared-view instrs)
                    phi-end
                    (&mut defs)
                    starts)))
              (set! start-defs starts.defs))))
        (set! starts.uses start-uses)
        (set! starts.defs start-defs)
        ;; The caller reuses the scratch rows. Clear only the words this block
        ;; could have touched, after freezing its immutable operand sets.
        (let
          [result : CompilerLiveUseDef
            (CompilerLiveUseDef
              (compiler-live-scratch-freeze-range (& uses) start-uses use-count)
              (compiler-live-scratch-freeze-range (& defs) start-defs def-count))]
          (compiler-live-scratch-clear-range! use-data start-uses use-count)
          (compiler-live-scratch-clear-range! def-data start-defs def-count)
          result)))))

;; Sparse form of `compiler-live-block-use-def-seq-with-scratch` with
;; conservative phi uses, for consumers whose per-block cost must not grow with
;; the function's var count (#8417), one instruction at a time: the caller walks
;; block `block`'s instructions in order. Appends the instruction's contribution
;; to the block's upward-exposed uses in `use-out` and its defs in `def-out`,
;; each id once per block: the same bits the dense form freezes, under the same
;; rules (a use counts unless an EARLIER instruction of the block defines it,
;; and leading phis record every use before any def). `phi-end` is the block's
;; compiler-live-leading-phi-count, and `id-count` is what
;; compiler-live-instr-use-ids! returned for this instruction, whose ids are in
;; compiler-live-instr-ids. `use-at` and `def-at` hold, per var, the last block
;; that recorded it as a use or a def; no entry equals `block` when the block's
;; first instruction is passed.
(define (compiler-live-instr-use-def-ids!
  [instrs : (& instrs ir.CompilerIrInstrSeq)]
  [index : i64]
  [phi-end : i64]
  [id-count : i64]
  [block : i64]
  [use-at : (&mut use-at (__tl_dyn-array i64))]
  [def-at : (&mut def-at (__tl_dyn-array i64))]
  [use-out : (&mut use-out live_ids.Vec)]
  [def-out : (&mut def-out live_ids.Vec)]) : unit
  (let
    [instr (ir.compiler-ir-instr-seq-borrow instrs index)]
    [ids : (__tl_dyn-array i64) (compiler-live-instr-ids)]
    [id : i64 0]
    (if (< id-count 0)
      ;; Wider than the extraction buffer: walk the bitset instead.
      (let
        [uses : CompilerLiveI64Set (compiler-live-instr-uses instr)]
        [bits : i64
          (* (compiler-live-set-word-count uses) (compiler-live-set-word-bits))]
        (while (< id bits)
          (when
            (!=
              (bit-and
                (compiler-live-set-word-at-bounded
                  uses
                  (compiler-live-set-word-index id))
                (compiler-live-set-bit-mask id))
              0)
            (compiler-live-use-id! use-at def-at block id use-out))
          (+= id 1)))
      (while (< id id-count)
        (compiler-live-use-id! use-at def-at block (array-ref ids id) use-out)
        (+= id 1)))
    (cond
      [(< (+ index 1) phi-end) unit]
      [(= (+ index 1) phi-end)
        (for [phi (iterator.range 0 phi-end)]
          (let
            [phi-instr (ir.compiler-ir-instr-seq-borrow instrs phi)]
            (compiler-live-def-id!
              def-at
              block
              (ir.compiler-ir-instr-dst phi-instr)
              def-out)))]
      [else
        (compiler-live-def-id!
          def-at
          block
          (ir.compiler-ir-instr-dst instr)
          def-out)])))

;; Ids outside the stamp rows are not the function's vars and are skipped.
(define (compiler-live-use-id!
  [use-at : (&mut use-at (__tl_dyn-array i64))]
  [def-at : (&mut def-at (__tl_dyn-array i64))]
  [block : i64]
  [var : i64]
  [use-out : (&mut use-out live_ids.Vec)]) : unit
  (when
    (and
      (>= var 0)
      (< var (array-length use-at))
      (!= (array-ref def-at var) block)
      (!= (array-ref use-at var) block))
    (set! (array-ref use-at var) block)
    (live_ids.push-ref! use-out var)))

(define (compiler-live-def-id!
  [def-at : (&mut def-at (__tl_dyn-array i64))]
  [block : i64]
  [var : i64]
  [def-out : (&mut def-out live_ids.Vec)]) : unit
  (when
    (and
      (>= var 0)
      (< var (array-length def-at))
      (!= (array-ref def-at var) block))
    (set! (array-ref def-at var) block)
    (live_ids.push-ref! def-out var)))

(define (compiler-live-instr-seq-last [instrs : ir.CompilerIrInstrSeq]) : CompilerLiveMaybeInstr
  (if (ir.compiler-ir-instr-seq-empty? instrs)
    No
    (Some
      (ir.compiler-ir-instr-seq-ref
        instrs
        (- (ir.compiler-ir-instr-seq-count instrs) 1)))))

(define (compiler-live-block-successors [block : (& ir.CompilerIrBlock)]) : CompilerLiveLabelSet
  (match block
    [(Block _ instrs)
      (let
        [count : i64 (ir.compiler-ir-instr-seq-count instrs)]
        (if (<= count 0)
          Nil
          (match (ir.compiler-ir-instr-seq-borrow instrs (- count 1))
            [(Jump target)
              (let
                [items : (__tl_dyn-array i64) (__tl_make-array i64 1)]
                (set! (array-ref items 0) target)
                (Dense items 1))]
            [(or (Branch _ true-label false-label)
                 (TotalEnumBranch _ true-label false-label))
              (if (= true-label false-label)
                (let
                  [items : (__tl_dyn-array i64) (__tl_make-array i64 1)]
                  (set! (array-ref items 0) true-label)
                  (Dense items 1))
                (let
                  [items : (__tl_dyn-array i64) (__tl_make-array i64 2)]
                  (set! (array-ref items 0) true-label)
                  (set! (array-ref items 1) false-label)
                  (Dense items 2)))]
            [(Switch _ _ cases default-label)
              (compiler-live-switch-case-successors
                (compiler-live-label-set-cons default-label Nil)
                (& cases))]
            [(TotalEnumSwitch _ _ cases default-label trap-label)
              (compiler-live-switch-case-successors
                (if (= trap-label (ir.compiler-ir-label-none))
                  (compiler-live-label-set-cons default-label Nil)
                  (compiler-live-label-set-insert
                    (compiler-live-label-set-cons default-label Nil)
                    trap-label))
                (& cases))]
            [_ Nil])))]))

(define (compiler-live-build-block-from-use-def
  [block : (& ir.CompilerIrBlock)]
  [use-def : CompilerLiveUseDef]
  [word-count : i64]
  [edge-precise? : bool]
  [uses-start : i64]
  [defs-start : i64]) : CompilerLiveBlock
  (match (owned_view.compiler-owned-reference-shared-view block)
    [(Block label instrs)
      (CompilerLiveBlock
        label
        use-def.uses
        use-def.defs
        (compiler-live-set-empty)
        (compiler-live-set-empty)
        (compiler-live-block-successors block)
        (compiler-live-instr-set-vec-empty)
        instrs
        word-count
        edge-precise?
        false
        uses-start
        defs-start
        0
        0)]))

(define (compiler-live-label-id-map-get
  [ids : (& ids live_label_map.Map)]
  [label : i64]) : i64
  (match (live_label_map.get-borrowed ids label)
    [(LookupFound slot) slot]
    [(LookupMissing) -1]))

(define (compiler-live-i64-array-prefix-copy
  [items : (__tl_dyn-array i64)]
  [count : i64]) : (__tl_dyn-array i64)
  (if (= count (array-length items))
    items
    (let
      [out : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      (for [i (iterator.range 0 count)]
        (set! (array-ref out i) (array-ref items i)))
      out)))

(define (compiler-live-label-set-fill-indexes!
  [labels : (& CompilerLiveLabelSet)]
  [ids : (& ids live_label_map.Map)]
  [items : (&mut items (__tl_dyn-array i64))]
  [index : i64]) : i64
  (match labels
    [(Nil) index]
    [(Dense label-items len)
      (let
        [write : i64 index]
        [i : i64 (- len 1)]
        (while (>= i 0)
          (let
            [slot : i64
              (compiler-live-label-id-map-get ids (array-ref label-items i))]
            (when (>= slot 0) (set! (array-ref items write) slot) (+= write 1)))
          (-= i 1))
        write)]))

(define (compiler-live-label-set-to-index-vec
  [labels : (& CompilerLiveLabelSet)]
  [ids : (& ids live_label_map.Map)]) : CompilerLiveIndexVec
  (let
    [items : (__tl_dyn-array i64)
      (__tl_make-array i64 (compiler-live-label-set-count labels))]
    [count : i64
      (compiler-live-label-set-fill-indexes! labels ids (&mut items) 0)]
    (CompilerLiveIndexVec (compiler-live-i64-array-prefix-copy items count))))

;; Precompute reverse CFG edges once. The worklist below only reprocesses
;; predecessors of a changed block, preserving deterministic source/RPO order.
(define (compiler-live-predecessor-counts-add!
  [successors : (& (__tl_dyn-array CompilerLiveIndexVec))]
  [counts : (&mut counts (__tl_dyn-array i64))]) : unit
  (for [source
    (iterator.range
      0
      (array-length
        (owned_view.compiler-owned-reference-shared-view successors)))]
    (let
      [row : CompilerLiveIndexVec
        (compiler-live-array-element-shared-view
          (owned_view.compiler-owned-reference-shared-view successors)
          source)]
      [items : (__tl_dyn-array i64) row.items]
      (for [i (iterator.range 0 (array-length items))]
        (let
          [target : i64 (array-ref items i)]
          (set! (array-ref counts target) (+ (array-ref counts target) 1))))
      unit)))

(define (compiler-live-predecessor-items-make
  [counts : (& (__tl_dyn-array i64))]
  [index : i64]
  [out : (&mut out (__tl_dyn-array CompilerLiveIndexVec))]) : unit
  (unless
    (>=
      index
      (array-length (owned_view.compiler-owned-reference-shared-view counts)))
    (set!
      (array-ref out index)
      (CompilerLiveIndexVec
        (__tl_make-array
          i64
          (array-ref
            (owned_view.compiler-owned-reference-shared-view counts)
            index))))
    (compiler-live-predecessor-items-make counts (+ index 1) out)))

(define (compiler-live-predecessor-fill!
  [successors : (& (__tl_dyn-array CompilerLiveIndexVec))]
  [predecessors : (__tl_dyn-array CompilerLiveIndexVec)]
  [next : (__tl_dyn-array i64)]) : unit
  (for [source
    (iterator.range
      0
      (array-length
        (owned_view.compiler-owned-reference-shared-view successors)))]
    (let
      [source-row : CompilerLiveIndexVec
        (compiler-live-array-element-shared-view
          (owned_view.compiler-owned-reference-shared-view successors)
          source)]
      [items : (__tl_dyn-array i64) source-row.items]
      (for [i (iterator.range 0 (array-length items))]
        (let
          [target : i64 (array-ref items i)]
          [slot : i64 (array-ref next target)]
          [target-row : CompilerLiveIndexVec
            (compiler-live-array-element-shared-view predecessors target)]
          [target-items : (__tl_dyn-array i64) target-row.items]
          (set! (array-ref target-items slot) source)
          (set! (array-ref next target) (+ slot 1))))
      unit)))

(define (compiler-live-predecessors-build
  [successors : (& (__tl_dyn-array CompilerLiveIndexVec))]) : (__tl_dyn-array
    CompilerLiveIndexVec)
  (let
    [count : i64
      (array-length
        (owned_view.compiler-owned-reference-shared-view successors))]
    [counts : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [out : (__tl_dyn-array CompilerLiveIndexVec)
      (__tl_make-array CompilerLiveIndexVec count)]
    [next : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (compiler-live-predecessor-counts-add! successors (&mut counts))
    (compiler-live-predecessor-items-make (& counts) 0 (&mut out))
    (compiler-live-predecessor-fill!
      successors
      (compiler-live-shared-view out)
      next)
    out))

(define (compiler-live-successor-live-out-graph-into!
  [successors : (& successors CompilerLiveIndexVec)]
  [graph : (& graph CompilerLiveBlockGraph)]
  [words : (& words (__tl_dyn-array i64))]
  [words-data : (MutPtr i64)]) : CompilerLiveRange
  (let
    [count : i64 (array-length successors.items)]
    [word-cap : i64 (array-length words)]
    [active-count : i64 0]
    [min-start : i64 word-cap]
    (if (= count 0)
      (begin
        (compiler-live-scratch-clear! words)
        (set! min-start 0))
      (let
        [s0 : i64 (array-ref successors.items 0)]
        (set!
          active-count
          (compiler-live-scratch-copy-set!
            words
            (& (array-ref graph.blocks s0).live-in)))
        (when
          (> active-count 0)
          (set! min-start (array-ref graph.blocks s0).live-in-start))
        (for [index (iterator.range 1 count)]
          (let
            [si : i64 (array-ref successors.items index)]
            [succ-len : i64
              (compiler-live-set-word-count
                (& (array-ref graph.blocks si).live-in))]
            (when
              (> succ-len 0)
              (let
                [s-start : i64 (array-ref graph.blocks si).live-in-start]
                (set!
                  active-count
                  (compiler-live-scratch-union-set-from!
                    words-data
                    active-count
                    (& (array-ref graph.blocks si).live-in)
                    s-start))
                (when (< s-start min-start) (set! min-start s-start))))))
        (if (= active-count 0)
          (set! min-start 0)
          (when (> min-start active-count) (set! min-start active-count)))))
    (CompilerLiveRange min-start active-count)))

(define (compiler-live-recompute-block-graph
  [block : CompilerLiveBlock]
  [graph : (& CompilerLiveBlockGraph)]
  [index : i64]
  [words : (& (__tl_dyn-array i64))]
  [words-data : (MutPtr i64)]
  [starts : CompilerLiveTransferStarts]) : CompilerLiveBlock
  (let
    [out-range : CompilerLiveRange
      (compiler-live-successor-live-out-graph-into!
        (& (array-ref graph.successors index))
        graph
        words
        words-data)]
    [live-out-count : i64 out-range.count]
    [live-out-start-cur : i64 out-range.start]
    [out-same? : bool
      (compiler-live-scratch-eq-set-from?
        words-data
        live-out-count
        (& block.live-out)
        (compiler-live-set-min live-out-start-cur block.live-out-start))]
    [live-out : CompilerLiveI64Set
      (if out-same?
        block.live-out
        (compiler-live-scratch-freeze-range
          words
          live-out-start-cur
          live-out-count))]
    [new-live-out-start : i64
      (if out-same?
        block.live-out-start
        (let
          [wc : i64 (compiler-live-set-word-count (& live-out))]
          (if (= wc 0)
            0
            (compiler-live-set-min live-out-start-cur wc))))]
    [live-in-count : i64
      (compiler-live-scratch-step-from!
        words
        live-out-count
        block.uses
        block.defs
        starts)]
    [live-in-start-raw : i64
      (if (> live-out-count 0)
        (compiler-live-set-min live-out-start-cur starts.uses)
        starts.uses)]
    [live-in-start-cur : i64
      (if (= live-in-count 0)
        0
        (compiler-live-set-min live-in-start-raw live-in-count))]
    [in-same? : bool
      (compiler-live-scratch-eq-set-from?
        words-data
        live-in-count
        (& block.live-in)
        (compiler-live-set-min live-in-start-cur block.live-in-start))]
    [live-in : CompilerLiveI64Set
      (if in-same?
        block.live-in
        (compiler-live-scratch-freeze-range
          words
          live-in-start-cur
          live-in-count))]
    [new-live-in-start : i64
      (if in-same?
        block.live-in-start
        live-in-start-cur)]
    (CompilerLiveBlock
      block.label
      block.uses
      block.defs
      live-in
      live-out
      block.successors
      block.instr-after
      block.ir-instrs
      block.word-count
      block.edge-precise?
      block.instr-after-filled?
      block.uses-start
      block.defs-start
      new-live-in-start
      new-live-out-start)))

;; Block transfer reuses the old set when its scratch result compares equal.
;; Worklist convergence can therefore compare backing identity and length.
(define (compiler-live-block-result-same?
  [left : (& CompilerLiveI64Set)]
  [right : (& CompilerLiveI64Set)]) : bool
  (and
    (= (compiler-live-set-word-count left) (compiler-live-set-word-count right))
    (unsafe
      (=
        (ptr->int (compiler-live-set-word-data left))
        (ptr->int (compiler-live-set-word-data right))))))

(define (compiler-live-block-liveness-eq?
  [left : (& CompilerLiveBlock)]
  [right : (& CompilerLiveBlock)]) : bool
  (and
    (compiler-live-block-result-same? (& left.live-in) (& right.live-in))
    (compiler-live-block-result-same? (& left.live-out) (& right.live-out))))

;; Unvisited blocks occupy a dense prefix. Requeued blocks sit above that
;; prefix, so a deduplicated max heap keeps the same reverse-postorder priority.
(defstruct CompilerLiveWorklist
  (unvisited i64)
  (heap (__tl_dyn-array i64))
  (count i64)
  (queued (__tl_dyn-array bool)))

(define (compiler-live-worklist-new [count : i64]) : CompilerLiveWorklist
  (CompilerLiveWorklist
    count
    (__tl_make-array i64 count)
    0
    (__tl_make-array bool count)))

(define (compiler-live-worklist-pick! [pending : (&mut CompilerLiveWorklist)]) : i64
  (when
    (= pending.count 0)
    (when (= pending.unvisited 0) (return -1))
    (-= pending.unvisited 1)
    (return pending.unvisited))
  (let
    [picked : i64 (array-ref pending.heap 0)]
    [count : i64 (- pending.count 1)]
    [last : i64 (array-ref pending.heap count)]
    [hole : i64 0]
    [child : i64 1]
    (set! pending.count count)
    (set! (array-ref pending.queued picked) false)
    (while (< child count)
      (when
        (and
          (< (+ child 1) count)
          (>
            (array-ref pending.heap (+ child 1))
            (array-ref pending.heap child)))
        (+= child 1))
      (when (>= last (array-ref pending.heap child)) (break))
      (set! (array-ref pending.heap hole) (array-ref pending.heap child))
      (set! hole child)
      (set! child (+ (* hole 2) 1)))
    (set! (array-ref pending.heap hole) last)
    picked))

(define (compiler-live-worklist-enqueue!
  [pending : (&mut CompilerLiveWorklist)]
  [slot : i64]) : unit
  (when
    (and (>= slot pending.unvisited) (not (array-ref pending.queued slot)))
    (let
      [hole : i64 pending.count]
      (+= pending.count 1)
      (set! (array-ref pending.queued slot) true)
      (while (> hole 0)
        (let
          [parent : i64 (/ (- hole 1) 2)]
          [item : i64 (array-ref pending.heap parent)]
          (when (>= item slot) (break))
          (set! (array-ref pending.heap hole) item)
          (set! hole parent)))
      (set! (array-ref pending.heap hole) slot))))

(define (compiler-live-worklist-enqueue-predecessors!
  [graph : (& CompilerLiveBlockGraph)]
  [slot : i64]
  [pending : (&mut CompilerLiveWorklist)]) : unit
  (let
    [row : CompilerLiveIndexVec
      (compiler-live-array-element-shared-view graph.predecessors slot)]
    [items : (__tl_dyn-array i64) row.items]
    (for [i (iterator.range 0 (array-length items))]
      (compiler-live-worklist-enqueue! pending (array-ref items i)))))

(define (compiler-live-instr-seq-fill-after!
  [instrs : ir.CompilerIrInstrSeq]
  [live-out : CompilerLiveI64Set]
  [out : (&mut out (__tl_dyn-array CompilerLiveI64Set))]
  [words : (__tl_dyn-array i64)]
  [edge-precise? : bool]) : unit
  (let
    [count : i64 (ir.compiler-ir-instr-seq-count instrs)]
    [index : i64 (- count 1)]
    [at-live-out? : bool true]
    [active-count : i64 (compiler-live-scratch-copy-set! (& words) live-out)]
    (while (>= index 0)
      ;; The final point is already a stored immutable set. Reuse it
      ;; rather than copying scratch once more at every block boundary.
      (set!
        (array-ref out index)
        (if at-live-out?
          (compiler-live-shared-view live-out)
          (compiler-live-scratch-freeze-trimmed (& words) active-count)))
      (set! at-live-out? false)
      (when
        (> index 0)
        (let
          [instr (ir.compiler-ir-instr-seq-borrow instrs index)]
          [ids : (__tl_dyn-array i64) (compiler-live-instr-ids)]
          [id-count : i64
            (if edge-precise?
              (compiler-live-instr-use-ids-nophi! (& instr))
              (compiler-live-instr-use-ids! (& instr)))]
          [def-var : i64 (ir.compiler-ir-instr-dst instr)]
          (set!
            active-count
            (if (< id-count 0)
              (let
                [instr-uses
                  (if edge-precise?
                    (compiler-live-instr-uses-nophi (& instr))
                    (compiler-live-instr-uses instr))]
                [instr-defs (compiler-live-instr-defs (& instr))]
                (compiler-live-scratch-step!
                  (& words)
                  active-count
                  instr-uses
                  instr-defs))
              (compiler-live-scratch-step-ids!
                (&mut words)
                active-count
                ids
                id-count
                def-var)))))
      (-= index 1))))

;; Compute `live-after` ONLY at the strictly-ascending instruction indices
;; `positions[0..pos-count)` into `out[0..pos-count)`. Walks backwards only
;; from `count - 1` down to `positions[0]` and avoids freezing bitsets at
;; unrequested instruction indices.
(define (compiler-live-instr-seq-fill-after-at!
  [instrs : (& instrs ir.CompilerIrInstrSeq)]
  [live-out : (& live-out CompilerLiveI64Set)]
  [positions : (& positions (__tl_dyn-array i64))]
  [pos-count : i64]
  [out : (&mut out (__tl_dyn-array CompilerLiveI64Set))]
  [words : (&mut words (__tl_dyn-array i64))]
  [edge-precise? : bool]) : unit
  (when
    (> pos-count 0)
    (let
      [count : i64 instrs.len]
      [stop : i64 (array-ref positions 0)]
      [cur-pos : i64 (- pos-count 1)]
      [next-target : i64 (array-ref positions cur-pos)]
      [index : i64 (- count 1)]
      [at-live-out? : bool true]
      [active-count : i64 (compiler-live-scratch-copy-set! words live-out)]
      [ids : (__tl_dyn-array i64) (compiler-live-instr-ids)]
      (while (>= index stop)
        (when
          (= index next-target)
          (set!
            (array-ref out cur-pos)
            (if at-live-out?
              (clone-compiler-live-i64-set live-out)
              (compiler-live-scratch-freeze-trimmed words active-count)))
          (-= cur-pos 1)
          (set!
            next-target
            (if (>= cur-pos 0)
              (array-ref positions cur-pos)
              -1)))
        (set! at-live-out? false)
        (when
          (> index stop)
          (let
            [id-count : i64
              (if edge-precise?
                (compiler-live-instr-use-ids-nophi!
                  (ir.compiler-ir-instr-seq-borrow instrs index))
                (compiler-live-instr-use-ids!
                  (ir.compiler-ir-instr-seq-borrow instrs index)))]
            [def-var : i64
              (ir.compiler-ir-instr-dst
                (ir.compiler-ir-instr-seq-borrow instrs index))]
            (set!
              active-count
              (if (< id-count 0)
                (let
                  [instr-uses
                    (if edge-precise?
                      (compiler-live-instr-uses-nophi
                        (ir.compiler-ir-instr-seq-borrow instrs index))
                      (compiler-live-instr-uses
                        (ir.compiler-ir-instr-seq-borrow instrs index)))]
                  [instr-defs
                    (compiler-live-instr-defs
                      (ir.compiler-ir-instr-seq-borrow instrs index))]
                  (compiler-live-scratch-step!
                    words
                    active-count
                    instr-uses
                    instr-defs))
                (compiler-live-scratch-step-ids!
                  words
                  active-count
                  ids
                  id-count
                  def-var)))))
        (-= index 1)))))

(define (compiler-live-fill-instr-after-block
  [ir-block : (& ir.CompilerIrBlock)]
  [block : CompilerLiveBlock]
  [words : (& (__tl_dyn-array i64))]
  [edge-precise? : bool]) : CompilerLiveBlock
  (match (owned_view.compiler-owned-reference-shared-view ir-block)
    [(Block _ instrs)
      (let
        [items : (__tl_dyn-array CompilerLiveI64Set)
          (__tl_make-array
            CompilerLiveI64Set
            (ir.compiler-ir-instr-seq-count instrs))]
        (compiler-live-instr-seq-fill-after!
          instrs
          (compiler-live-shared-view block.live-out)
          (&mut items)
          (owned_view.compiler-owned-reference-shared-view words)
          edge-precise?)
        (CompilerLiveBlock
          block.label
          block.uses
          block.defs
          block.live-in
          block.live-out
          block.successors
          (CompilerLiveInstrSetVec items)
          block.ir-instrs
          block.word-count
          block.edge-precise?
          true
          block.uses-start
          block.defs-start
          block.live-in-start
          block.live-out-start))]))

(define (compiler-live-single-block-graph-if-acyclic
  [seq : (& seq ir.CompilerIrBlockSeq)]
  [vars : i64]
  [edge-precise? : bool]) : CompilerLiveBlockGraph
  (let
    [word-count : i64 (compiler-live-var-word-count vars)]
    [uses : (__tl_dyn-array i64) (__tl_make-array i64 word-count)]
    [defs : (__tl_dyn-array i64) (__tl_make-array i64 word-count)]
    [transfer : CompilerLiveTransferStarts
      (CompilerLiveTransferStarts word-count word-count)]
    [ir-block : (& seq ir.CompilerIrBlock)
      (ir.compiler-ir-block-seq-borrow seq 0)]
    [label : i64
      (match ir-block
        [(Block blk-label _) blk-label])]
    [instrs : ir.CompilerIrInstrSeq
      (match (ir.compiler-ir-block-seq-ref seq 0)
        [(Block _ blk-instrs) blk-instrs])]
    [instrs-for-block : ir.CompilerIrInstrSeq
      (match (ir.compiler-ir-block-seq-ref seq 0)
        [(Block _ blk-instrs) blk-instrs])]
    [use-def : CompilerLiveUseDef
      (compiler-live-block-use-def-seq-with-scratch
        instrs
        uses
        defs
        edge-precise?
        (&mut transfer))]
    [live-in-copy : CompilerLiveI64Set
      (clone-compiler-live-i64-set (& use-def.uses))]
    [live-in-wc : i64 (compiler-live-set-word-count (& live-in-copy))]
    [live-in-start : i64
      (if (= live-in-wc 0)
        0
        (compiler-live-set-min transfer.uses live-in-wc))]
    [succs : CompilerLiveLabelSet (compiler-live-block-successors ir-block)]
    [live-block : CompilerLiveBlock
      (CompilerLiveBlock
        label
        use-def.uses
        use-def.defs
        live-in-copy
        (compiler-live-set-empty)
        succs
        (compiler-live-instr-set-vec-empty)
        instrs-for-block
        word-count
        edge-precise?
        false
        transfer.uses
        transfer.defs
        live-in-start
        0)]
    [blocks : (__tl_dyn-array CompilerLiveBlock)
      (__tl_make-array CompilerLiveBlock 1)]
    [ids : live_label_map.Map (live_label_map.with-capacity 3)]
    [empty-vec : CompilerLiveIndexVec
      (CompilerLiveIndexVec (__tl_make-array i64 0))]
    [successors : (__tl_dyn-array CompilerLiveIndexVec)
      (__tl_make-array CompilerLiveIndexVec 1)]
    [predecessors : (__tl_dyn-array CompilerLiveIndexVec)
      (__tl_make-array CompilerLiveIndexVec 1)]
    [_ins : bool (live_label_map.insert-if-absent-ref! (&mut ids) label 0)]
    (set! (array-ref blocks 0) live-block)
    (set! (array-ref successors 0) empty-vec)
    (set!
      (array-ref predecessors 0)
      (CompilerLiveIndexVec (__tl_make-array i64 0)))
    (CompilerLiveBlockGraph ids blocks successors predecessors)))

(define (compiler-live-single-block-acyclic?
  [seq : (& seq ir.CompilerIrBlockSeq)]) : bool
  (if (!= (ir.compiler-ir-block-seq-count seq) 1)
    false
    (match (ir.compiler-ir-block-seq-borrow seq 0)
      [(Block label instrs)
        (let
          [count : i64 (ir.compiler-ir-instr-seq-count instrs)]
          (if (<= count 0)
            true
            (match (ir.compiler-ir-instr-seq-borrow instrs (- count 1))
              [(Jump target) (!= target label)]
              [(or (Branch _ t f) (TotalEnumBranch _ t f))
                (and (!= t label) (!= f label))]
              [(or (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _)) false]
              [_ true])))])))

(define (compiler-live-analyze-function [func : (& ir.CompilerIrFunction)]) : CompilerFunctionLiveness
  (match (owned_view.compiler-owned-reference-shared-view func)
    [(Function _ _ _ vars blocks _ _)
      (let
        [seq : ir.CompilerIrBlockSeq
          (compiler-live-ir-block-list-to-seq (& blocks))]
        (if (compiler-live-single-block-acyclic? (& seq))
          (let
            [graph : CompilerLiveBlockGraph
              (compiler-live-single-block-graph-if-acyclic (& seq) vars false)]
            (Liveness graph.ids graph.blocks))
          (let
            [word-count : i64 (compiler-live-var-word-count vars)]
            [build : CompilerLiveFunctionGraphBuild
              (compiler-live-function-graph-build seq vars false)]
            [graph : CompilerLiveBlockGraph
              (compiler-live-fixpoint build.graph word-count (& build.starts))]
            (Liveness graph.ids graph.blocks))))]))

;; ---------------------------------------------------------------------------
;; Edge-precise (SSA) phi liveness -- used by scalar opt2 allocation and its
;; coalescer. The backend consumes the resulting plan, not this analysis
;; directly.
;;
;; The baseline liveness above treats a phi `P = phi[(V_i, B_i)]` as USING every
;; input V_i AT THE PHI BLOCK (compiler-live-instr-uses returns all inputs). That
;; is sound (conservative) but over-approximate: it makes a back-edge / merge
;; input appear live-in to the phi block from EVERY predecessor, leaking the input
;; backward through edges it never travels and around the loop. The result is a
;; loop-carried phi value whose live segments SPURIOUSLY overlap the carry's own
;; segments (e.g. an increment value live at points BEFORE its own definition), so
;; the interference-gated coalescer refuses to join the carry into one interval.
;;
;; Edge-precise liveness instead attributes each phi input to its OWN predecessor
;; edge (LLVM PHIElimination semantics: the input is a COPY at the end of the
;; predecessor): phi inputs are NOT uses at the phi block, and each input V_i is
;; added to the live-out of its predecessor B_i. This removes the spurious overlap
;; while staying SOUND (it is the exact SSA interference). Scalar opt2 uses it
;; for allocation/eviction as well as the precise side of coalescing; the
;; coalescer's live-out-input exclusion separately retains its deliberately
;; conservative segment view. Bootstrap fixpoint and focused interval tests
;; guard both consumers.
;; ---------------------------------------------------------------------------
(define (compiler-live-instr-uses-nophi [instr : (& ir.CompilerIrInstr)]) : CompilerLiveI64Set
  (match instr
    [(Phi _ _ _) (compiler-live-set-empty)]
    [_ (compiler-live-instr-uses instr)]))

;; In-place insert into a uniquely-owned `CompilerLiveI64Set` (e.g. a freshly
;; constructed `phi-out` slot): mutates `words` in place when within capacity
;; and doubles capacity when growing so building a block's phi-out set is O(1)
;; amortized instead of O(W^2) copies.
(define (compiler-live-set-insert-owned
  [set : CompilerLiveI64Set]
  [value : i64]) : CompilerLiveI64Set
  (if (< value 0)
    set
    (let
      [word : i64 (compiler-live-set-word-index value)]
      [mask : i64 (compiler-live-set-bit-mask value)]
      [words : (__tl_dyn-array i64) set.words]
      [len : i64 (array-length words)]
      (if (< word len)
        (let
          [existing : i64 (array-ref words word)]
          (when
            (= (bit-and existing mask) 0)
            (set! (array-ref words word) (bit-or existing mask)))
          (CompilerLiveI64Set words))
        (let
          [next : (__tl_dyn-array i64)
            (compiler-live-set-copy-with-capacity
              (CompilerLiveI64Set words)
              (+ word 1))]
          (set! (array-ref next word) mask)
          (CompilerLiveI64Set next))))))

;; Accumulate every phi input (V, predLabel) of one phi into phi-out[ids[predLabel]].
(define (compiler-live-phi-out-add-inputs!
  [inputs : (& ir.CompilerIrPhiInputSeq)]
  [ids : (& ids live_label_map.Map)]
  [phi-out : (&mut (__tl_dyn-array CompilerLiveI64Set))]
  [phi-out-starts : (&mut (__tl_dyn-array i64))]) : unit
  (let
    [start : i64 inputs.start]
    [end : i64 (+ start inputs.len)]
    [phi-len : i64 (array-length phi-out)]
    (for [idx (iterator.range start end)]
      (match (& (array-ref inputs.slots idx).value)
        [(Var v)
          (let
            [slot : i64
              (compiler-live-label-id-map-get
                ids
                (array-ref inputs.slots idx).label)]
            (when
              (and (>= slot 0) (< slot phi-len))
              (when
                (>= v 0)
                (let
                  [vw : i64 (compiler-live-set-word-index v)]
                  [prev-s : i64 (array-ref phi-out-starts slot)]
                  (when
                    (or (< prev-s 0) (< vw prev-s))
                    (set! (array-ref phi-out-starts slot) vw))))
              (let
                [prev : CompilerLiveI64Set
                  (replace! (array-ref phi-out slot) (compiler-live-set-empty))]
                (set!
                  (array-ref phi-out slot)
                  (compiler-live-set-insert-owned prev v)))))]
        [_ unit]))))

(define (compiler-live-phi-out-add-seq!
  [instrs : (& ir.CompilerIrInstrSeq)]
  [ids : (& ids live_label_map.Map)]
  [phi-out : (&mut (__tl_dyn-array CompilerLiveI64Set))]
  [phi-out-starts : (&mut (__tl_dyn-array i64))]) : unit
  (let
    [count : i64 (ir.compiler-ir-instr-seq-count instrs)]
    (for [i (iterator.range 0 count)]
      (match (ir.compiler-ir-instr-seq-borrow instrs i)
        [(Phi _ inputs _)
          (compiler-live-phi-out-add-inputs!
            (& inputs)
            ids
            phi-out
            phi-out-starts)]
        [_ unit]))))

(define (compiler-live-recompute-block-graph-ep
  [block : CompilerLiveBlock]
  [graph : (& CompilerLiveBlockGraph)]
  [index : i64]
  [phi-out : (& (__tl_dyn-array CompilerLiveI64Set))]
  [phi-out-starts : (& (__tl_dyn-array i64))]
  [words : (& (__tl_dyn-array i64))]
  [words-data : (MutPtr i64)]
  [starts : CompilerLiveTransferStarts]) : CompilerLiveBlock
  (let
    [out-range : CompilerLiveRange
      (compiler-live-successor-live-out-graph-into!
        (& (array-ref graph.successors index))
        graph
        words
        words-data)]
    [live-out-count : i64 out-range.count]
    [live-out-start-cur : i64 out-range.start]
    [_phi : unit
      (when
        (and (>= index 0) (< index (array-length phi-out)))
        (let
          [phi-len : i64
            (compiler-live-set-word-count (& (array-ref phi-out index)))]
          (when
            (> phi-len 0)
            (let
              [p-raw : i64 (array-ref phi-out-starts index)]
              [p-start : i64
                (if (< p-raw 0)
                  0
                  (compiler-live-set-min p-raw phi-len))]
              [had-out? : bool (> live-out-count 0)]
              (set!
                live-out-count
                (compiler-live-set-trim-length
                  words
                  (compiler-live-scratch-union-set-from!
                    words-data
                    live-out-count
                    (& (array-ref phi-out index))
                    p-start)))
              (set!
                live-out-start-cur
                (if (= live-out-count 0)
                  0
                  (compiler-live-set-min
                    (if had-out?
                      (compiler-live-set-min live-out-start-cur p-start)
                      p-start)
                    live-out-count)))))))]
    [out-same? : bool
      (compiler-live-scratch-eq-set-from?
        words-data
        live-out-count
        (& block.live-out)
        (compiler-live-set-min live-out-start-cur block.live-out-start))]
    [live-out : CompilerLiveI64Set
      (if out-same?
        block.live-out
        (compiler-live-scratch-freeze-range
          words
          live-out-start-cur
          live-out-count))]
    [new-live-out-start : i64
      (if out-same?
        block.live-out-start
        (let
          [wc : i64 (compiler-live-set-word-count (& live-out))]
          (if (= wc 0)
            0
            (compiler-live-set-min live-out-start-cur wc))))]
    [live-in-count : i64
      (compiler-live-scratch-step-from!
        words
        live-out-count
        block.uses
        block.defs
        starts)]
    [live-in-start-raw : i64
      (if (> live-out-count 0)
        (compiler-live-set-min live-out-start-cur starts.uses)
        starts.uses)]
    [live-in-start-cur : i64
      (if (= live-in-count 0)
        0
        (compiler-live-set-min live-in-start-raw live-in-count))]
    [in-same? : bool
      (compiler-live-scratch-eq-set-from?
        words-data
        live-in-count
        (& block.live-in)
        (compiler-live-set-min live-in-start-cur block.live-in-start))]
    [live-in : CompilerLiveI64Set
      (if in-same?
        block.live-in
        (compiler-live-scratch-freeze-range
          words
          live-in-start-cur
          live-in-count))]
    [new-live-in-start : i64
      (if in-same?
        block.live-in-start
        live-in-start-cur)]
    (CompilerLiveBlock
      block.label
      block.uses
      block.defs
      live-in
      live-out
      block.successors
      block.instr-after
      block.ir-instrs
      block.word-count
      block.edge-precise?
      block.instr-after-filled?
      block.uses-start
      block.defs-start
      new-live-in-start
      new-live-out-start)))

(define (compiler-live-fixpoint-ep
  [graph : CompilerLiveBlockGraph]
  [phi-out : (& (__tl_dyn-array CompilerLiveI64Set))]
  [phi-out-starts : (& (__tl_dyn-array i64))]
  [word-count : i64]
  [starts : (& (__tl_dyn-array CompilerLiveTransferStarts))]) : CompilerLiveBlockGraph
  (let
    [blocks : (__tl_dyn-array CompilerLiveBlock)
      (compiler-live-shared-view graph.blocks)]
    [pending : CompilerLiveWorklist
      (compiler-live-worklist-new (array-length graph.blocks))]
    [words : (__tl_dyn-array i64) (__tl_make-array i64 word-count)]
    [words-data : (MutPtr i64)
      (unsafe
        (__tl_array-data words))]
    [done : bool false]
    (while (not done)
      (let
        [index : i64 (compiler-live-worklist-pick! (&mut pending))]
        (if (< index 0)
          (set! done true)
          (let
            [block : CompilerLiveBlock
              (compiler-live-array-element-shared-view blocks index)]
            [updated : CompilerLiveBlock
              (compiler-live-recompute-block-graph-ep
                (compiler-live-shared-view block)
                (& graph)
                index
                phi-out
                phi-out-starts
                (& words)
                words-data
                (CompilerLiveTransferStarts
                  (array-ref starts index).uses
                  (array-ref starts index).defs))]
            (unless
              (compiler-live-block-liveness-eq? (& block) (& updated))
              (set! (array-ref blocks index) updated)
              (compiler-live-worklist-enqueue-predecessors!
                (& graph)
                index
                (&mut pending)))))))
    graph))

;; The analysis reads nothing but the block list, so callers holding blocks
;; without a whole CompilerIrFunction (the backend's stack-slot colorer runs on
;; the final rewritten blocks) enter here directly.
(define (compiler-live-block-graph-edge-precise
  [seq : (& seq ir.CompilerIrBlockSeq)]
  [vars : i64]) : CompilerLiveBlockGraph
  (if (compiler-live-single-block-acyclic? seq)
    (compiler-live-single-block-graph-if-acyclic seq vars true)
    (let
      [word-count : i64 (compiler-live-var-word-count vars)]
      [build : CompilerLiveFunctionGraphBuild
        (compiler-live-function-graph-build
          (owned_view.compiler-owned-reference-shared-view seq)
          vars
          true)]
      [graph0 : CompilerLiveBlockGraph build.graph]
      [n : i64 (array-length graph0.blocks)]
      [phi-out : (__tl_dyn-array CompilerLiveI64Set)
        (__tl_make-array CompilerLiveI64Set n)]
      [phi-out-starts : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      (for [i (iterator.range 0 n)]
        (set! (array-ref phi-out i) (compiler-live-set-empty))
        (set! (array-ref phi-out-starts i) -1))
      (if (compiler-live-phi-out-build-seq!
        seq
        (& graph0.ids)
        (&mut phi-out)
        (&mut phi-out-starts))
        (compiler-live-fixpoint-ep
          graph0
          (& phi-out)
          (& phi-out-starts)
          word-count
          (& build.starts))
        (compiler-live-fixpoint graph0 word-count (& build.starts))))))

(define (compiler-live-analyze-blocks-edge-precise
  [blocks : (& ir.CompilerIrBlockList)]
  [vars : i64]) : CompilerFunctionLiveness
  (let
    [seq : ir.CompilerIrBlockSeq (compiler-live-ir-block-list-to-seq blocks)]
    [graph : CompilerLiveBlockGraph
      (compiler-live-block-graph-edge-precise (& seq) vars)]
    (Liveness graph.ids graph.blocks)))

;; Block-boundary edge-precise liveness only: the fixpoint's live-in/live-out
;; per block, without the per-instruction sets. For a consumer that walks the
;; few blocks it cares about itself (the optimizer's loop pressure estimate).
(define (compiler-live-analyze-block-bounds-edge-precise
  [blocks : (& ir.CompilerIrBlockList)]
  [vars : i64]) : CompilerFunctionLiveness
  (let
    [seq : ir.CompilerIrBlockSeq (compiler-live-ir-block-list-to-seq blocks)]
    [graph : CompilerLiveBlockGraph
      (compiler-live-block-graph-edge-precise (& seq) vars)]
    (Liveness graph.ids graph.blocks)))

(define (compiler-live-set-first-nonzero-word
  [set : (& set CompilerLiveI64Set)]) : i64
  (let
    [wc : i64 (array-length set.words)]
    [i : i64 0]
    (while (< i wc)
      (when (!= (array-ref set.words i) 0) (return i))
      (+= i 1))
    wc))

(define (compiler-live-phi-out-build-seq-marking!
  [blocks : (& blocks ir.CompilerIrBlockSeq)]
  [ids : (& ids live_label_map.Map)]
  [phi-out : (&mut (__tl_dyn-array CompilerLiveI64Set))]
  [phi-out-starts : (&mut (__tl_dyn-array i64))]
  [block-has-phi : (&mut (__tl_dyn-array bool))]) : bool
  (let
    [count : i64 (ir.compiler-ir-block-seq-count blocks)]
    [any-phi? : bool false]
    (for [i (iterator.range 0 count)]
      (match (ir.compiler-ir-block-seq-borrow blocks i)
        [(Block _ instrs)
          (let
            [icount : i64 (ir.compiler-ir-instr-seq-count instrs)]
            (for [j (iterator.range 0 icount)]
              (match (ir.compiler-ir-instr-seq-borrow instrs j)
                [(Phi _ inputs _)
                  (set! any-phi? true)
                  (set! (array-ref block-has-phi i) true)
                  (compiler-live-phi-out-add-inputs!
                    (& inputs)
                    ids
                    phi-out
                    phi-out-starts)]
                [_ unit])))]))
    any-phi?))

(define (compiler-live-clone-label-set
  [labels : (& labels CompilerLiveLabelSet)]) : CompilerLiveLabelSet
  (match labels
    [(Nil) Nil]
    [(Dense items len)
      (let
        [copy : (__tl_dyn-array i64) (__tl_make-array i64 len)]
        (for [i (iterator.range 0 len)]
          (set! (array-ref copy i) (array-ref items i)))
        (Dense copy len))]))

;; Build edge-precise liveness reusing `baseline`'s per-block `uses`/`defs` and
;; successors for every block that contains no `Phi` instruction (typically 80%+
;; of blocks even in phi-bearing functions). Only phi-bearing blocks recompute
;; `use-def` in edge-precise mode.
(define (compiler-live-analyze-function-edge-precise-from-baseline
  [func : (& func ir.CompilerIrFunction)]
  [baseline : (& baseline CompilerFunctionLiveness)]) : CompilerFunctionLiveness
  (match func
    [(Function _ _ _ vars blocks _ _)
      (let
        [seq : ir.CompilerIrBlockSeq
          (compiler-live-ir-block-list-to-seq (& blocks))]
        [count : i64 (ir.compiler-ir-block-seq-count (& seq))]
        (if (compiler-live-single-block-acyclic? (& seq))
          (let
            [graph : CompilerLiveBlockGraph
              (compiler-live-single-block-graph-if-acyclic (& seq) vars true)]
            (Liveness graph.ids graph.blocks))
          (match baseline
            [(Liveness base-ids base-blocks)
              (if (!= (array-length base-blocks) count)
                (compiler-live-analyze-blocks-edge-precise (& blocks) vars)
                (let
                  [word-count : i64 (compiler-live-var-word-count vars)]
                  [phi-out : (__tl_dyn-array CompilerLiveI64Set)
                    (__tl_make-array CompilerLiveI64Set count)]
                  [phi-out-starts : (__tl_dyn-array i64)
                    (__tl_make-array i64 count)]
                  [block-has-phi : (__tl_dyn-array bool)
                    (__tl_make-array bool count)]
                  (for [i (iterator.range 0 count)]
                    (set! (array-ref phi-out i) (compiler-live-set-empty))
                    (set! (array-ref phi-out-starts i) -1))
                  (let
                    [any-phi? : bool
                      (compiler-live-phi-out-build-seq-marking!
                        (& seq)
                        (& base-ids)
                        (&mut phi-out)
                        (&mut phi-out-starts)
                        (&mut block-has-phi))]
                    (if (not any-phi?)
                      (compiler-live-analyze-blocks-edge-precise
                        (& blocks)
                        vars)
                      (let
                        [out-blocks : (__tl_dyn-array CompilerLiveBlock)
                          (__tl_make-array CompilerLiveBlock count)]
                        [starts : (__tl_dyn-array CompilerLiveTransferStarts)
                          (__tl_make-array CompilerLiveTransferStarts count)]
                        (for [i (iterator.range 0 count)]
                          (if (array-ref block-has-phi i)
                            (let
                              [use-words : (__tl_dyn-array i64)
                                (__tl_make-array i64 word-count)]
                              [def-words : (__tl_dyn-array i64)
                                (__tl_make-array i64 word-count)]
                              [block-starts : CompilerLiveTransferStarts
                                (CompilerLiveTransferStarts
                                  word-count
                                  word-count)]
                              [ir-instrs : ir.CompilerIrInstrSeq
                                (match (ir.compiler-ir-block-seq-ref (& seq) i)
                                  [(Block _ instrs) instrs])]
                              [use-def : CompilerLiveUseDef
                                (compiler-live-block-use-def-seq-with-scratch
                                  ir-instrs
                                  use-words
                                  def-words
                                  true
                                  (&mut block-starts))]
                              (set! (array-ref starts i) block-starts)
                              (set!
                                (array-ref out-blocks i)
                                (CompilerLiveBlock
                                  (array-ref base-blocks i).label
                                  use-def.uses
                                  use-def.defs
                                  (compiler-live-set-empty)
                                  (compiler-live-set-empty)
                                  (compiler-live-clone-label-set
                                    (& (array-ref base-blocks i).successors))
                                  (compiler-live-instr-set-vec-empty)
                                  (match (ir.compiler-ir-block-seq-ref
                                    (& seq)
                                    i)
                                    [(Block _ instrs2) instrs2])
                                  word-count
                                  true
                                  false
                                  block-starts.uses
                                  block-starts.defs
                                  0
                                  0)))
                            (begin
                              (set!
                                (array-ref starts i)
                                (CompilerLiveTransferStarts
                                  (array-ref base-blocks i).uses-start
                                  (array-ref base-blocks i).defs-start))
                              (set!
                                (array-ref out-blocks i)
                                (CompilerLiveBlock
                                  (array-ref base-blocks i).label
                                  (clone-compiler-live-i64-set
                                    (& (array-ref base-blocks i).uses))
                                  (clone-compiler-live-i64-set
                                    (& (array-ref base-blocks i).defs))
                                  (compiler-live-set-empty)
                                  (compiler-live-set-empty)
                                  (compiler-live-clone-label-set
                                    (& (array-ref base-blocks i).successors))
                                  (compiler-live-instr-set-vec-empty)
                                  (match (ir.compiler-ir-block-seq-ref
                                    (& seq)
                                    i)
                                    [(Block _ ir-instrs) ir-instrs])
                                  word-count
                                  true
                                  false
                                  (array-ref base-blocks i).uses-start
                                  (array-ref base-blocks i).defs-start
                                  0
                                  0)))))
                        (let
                          [graph0 : CompilerLiveBlockGraph
                            (compiler-live-block-graph-build-from-array
                              out-blocks)]
                          [solved : CompilerLiveBlockGraph
                            (compiler-live-fixpoint-ep
                              graph0
                              (& phi-out)
                              (& phi-out-starts)
                              word-count
                              (& starts))]
                          (Liveness solved.ids solved.blocks)))))))])))]))

(define (compiler-live-analyze-function-edge-precise
  [func : (& ir.CompilerIrFunction)]) : CompilerFunctionLiveness
  (match (owned_view.compiler-owned-reference-shared-view func)
    [(Function _ _ _ vars blocks _ _)
      (compiler-live-analyze-blocks-edge-precise (& blocks) vars)]))

(define (compiler-live-function-block-index
  [liveness : (& CompilerFunctionLiveness)]
  [label : i64]) : i64
  (match liveness
    [(Liveness ids _) (compiler-live-label-id-map-get (& ids) label)]))

(define (compiler-live-function-find-block
  [liveness : (& CompilerFunctionLiveness)]
  [label : i64]) : CompilerLiveMaybeBlock
  (match (owned_view.compiler-owned-reference-shared-view liveness)
    [(Liveness ids blocks)
      (let
        [index : i64 (compiler-live-label-id-map-get (& ids) label)]
        (if (>= index 0)
          (Some (compiler-live-array-element-shared-view blocks index))
          No))]))

;; O(1) index-checked block lookup for sequential block walkers that hold both
;; the IR block index and its label. Falls back to label-map lookup on mismatch.
(define (compiler-live-function-block-index-at
  [liveness : (& CompilerFunctionLiveness)]
  [hint-index : i64]
  [label : i64]) : i64
  (match liveness
    [(Liveness ids blocks)
      (if (and
        (>= hint-index 0)
        (< hint-index (array-length blocks))
        (= (array-ref blocks hint-index).label label))
        hint-index
        (compiler-live-label-id-map-get (& ids) label))]))

(define (compiler-live-function-block-live-in-borrow
  [liveness : (& liveness CompilerFunctionLiveness)]
  [slot : i64]) : (& liveness CompilerLiveI64Set)
  (match liveness
    [(Liveness _ blocks) (& (array-ref blocks slot).live-in)]))

(define (compiler-live-function-block-live-out-borrow
  [liveness : (& liveness CompilerFunctionLiveness)]
  [slot : i64]) : (& liveness CompilerLiveI64Set)
  (match liveness
    [(Liveness _ blocks) (& (array-ref blocks slot).live-out)]))

(define (compiler-live-function-block-live-in-start
  [liveness : (& CompilerFunctionLiveness)]
  [slot : i64]) : i64
  (match liveness
    [(Liveness _ blocks) (array-ref blocks slot).live-in-start]))

(define (compiler-live-function-block-live-out-start
  [liveness : (& CompilerFunctionLiveness)]
  [slot : i64]) : i64
  (match liveness
    [(Liveness _ blocks) (array-ref blocks slot).live-out-start]))

(define (compiler-live-function-block-word-count
  [liveness : (& CompilerFunctionLiveness)]
  [slot : i64]) : i64
  (match liveness
    [(Liveness _ blocks) (array-ref blocks slot).word-count]))

(define (compiler-live-function-block-edge-precise?
  [liveness : (& CompilerFunctionLiveness)]
  [slot : i64]) : bool
  (match liveness
    [(Liveness _ blocks) (array-ref blocks slot).edge-precise?]))

(define (compiler-live-block-defs [block : CompilerLiveBlock]) : CompilerLiveI64Set
  block.defs)

(define (compiler-live-block-live-in [block : CompilerLiveBlock]) : CompilerLiveI64Set
  block.live-in)

(define (compiler-live-block-live-out [block : CompilerLiveBlock]) : CompilerLiveI64Set
  block.live-out)

(define (compiler-live-block-instr-after [block : CompilerLiveBlock]) : CompilerLiveInstrSetVec
  (if block.instr-after-filled?
    block.instr-after
    (let
      [count : i64 (ir.compiler-ir-instr-seq-count block.ir-instrs)]
      (if (= count 0)
        (compiler-live-instr-set-vec-empty)
        (let
          [words : (__tl_dyn-array i64) (__tl_make-array i64 block.word-count)]
          [items : (__tl_dyn-array CompilerLiveI64Set)
            (__tl_make-array CompilerLiveI64Set count)]
          (compiler-live-instr-seq-fill-after!
            block.ir-instrs
            block.live-out
            (&mut items)
            words
            block.edge-precise?)
          (CompilerLiveInstrSetVec items))))))

(define (compiler-live-instr-set-vec-nth
  [sets : (& sets CompilerLiveInstrSetVec)]
  [index : i64]) : CompilerLiveI64Set
  (let
    [items : (__tl_dyn-array CompilerLiveI64Set)
      (owned_view.compiler-owned-reference-shared-view (& sets.items))]
    (if (or (< index 0) (>= index (array-length items)))
      (compiler-live-set-empty)
      (owned_view.compiler-owned-element-view items index))))

(define (compiler-live-after
  [liveness : (& CompilerFunctionLiveness)]
  [label : i64]
  [index : i64]) : CompilerLiveI64Set
  (match (compiler-live-function-find-block liveness label)
    [(Some block)
      (let
        [block-instr-after (compiler-live-block-instr-after block)]
        (compiler-live-instr-set-vec-nth block-instr-after index))]
    [(No) (compiler-live-set-empty)]))

;; Dense-array path for liveness analysis.
;; Avoids linked-list allocation overhead in the hot self-compile path.
(define (compiler-live-ir-block-list-to-seq
  [blocks : (& ir.CompilerIrBlockList)]) : ir.CompilerIrBlockSeq
  (match (owned_view.compiler-owned-reference-shared-view blocks)
    [(Array seq) seq]))

(define (compiler-live-build-block-array-with
  [blocks : (& blocks ir.CompilerIrBlockSeq)]
  [vars : i64]
  [edge-precise? : bool]
  [starts : (&mut (__tl_dyn-array CompilerLiveTransferStarts))]) : (__tl_dyn-array
    CompilerLiveBlock)
  (let
    [count : i64 (ir.compiler-ir-block-seq-count blocks)]
    [out : (__tl_dyn-array CompilerLiveBlock)
      (__tl_make-array CompilerLiveBlock count)]
    [word-count : i64 (compiler-live-var-word-count vars)]
    [uses : (__tl_dyn-array i64) (__tl_make-array i64 word-count)]
    [defs : (__tl_dyn-array i64) (__tl_make-array i64 word-count)]
    (for [i (iterator.range 0 count)]
      (let
        [block (ir.compiler-ir-block-seq-ref blocks i)]
        [transfer : CompilerLiveTransferStarts
          (CompilerLiveTransferStarts word-count word-count)]
        (match (compiler-live-shared-view block)
          [(Block _ instrs)
            (set!
              (array-ref out i)
              (compiler-live-build-block-from-use-def
                (& block)
                (compiler-live-block-use-def-seq-with-scratch
                  instrs
                  (compiler-live-shared-view uses)
                  (compiler-live-shared-view defs)
                  edge-precise?
                  (&mut transfer))
                word-count
                edge-precise?
                transfer.uses
                transfer.defs))])
        (when (< i (array-length starts)) (set! (array-ref starts i) transfer))))
    out))

(define (compiler-live-build-block-array
  [blocks : (& ir.CompilerIrBlockSeq)]
  [vars : i64]) : (__tl_dyn-array CompilerLiveBlock)
  (let
    [starts : (__tl_dyn-array CompilerLiveTransferStarts)
      (__tl_make-array CompilerLiveTransferStarts 0)]
    (compiler-live-build-block-array-with blocks vars false (&mut starts))))

(define (compiler-live-build-block-array-nophi
  [blocks : (& ir.CompilerIrBlockSeq)]
  [vars : i64]) : (__tl_dyn-array CompilerLiveBlock)
  (let
    [starts : (__tl_dyn-array CompilerLiveTransferStarts)
      (__tl_make-array CompilerLiveTransferStarts 0)]
    (compiler-live-build-block-array-with blocks vars true (&mut starts))))

(define (compiler-live-phi-out-build-seq!
  [blocks : (& blocks ir.CompilerIrBlockSeq)]
  [ids : (& ids live_label_map.Map)]
  [phi-out : (&mut (__tl_dyn-array CompilerLiveI64Set))]
  [phi-out-starts : (&mut (__tl_dyn-array i64))]) : bool
  (let
    [count : i64 (ir.compiler-ir-block-seq-count blocks)]
    [any-phi? : bool false]
    (for [i (iterator.range 0 count)]
      (match (ir.compiler-ir-block-seq-borrow blocks i)
        [(Block _ instrs)
          (let
            [icount : i64 (ir.compiler-ir-instr-seq-count instrs)]
            (for [j (iterator.range 0 icount)]
              (match (ir.compiler-ir-instr-seq-borrow instrs j)
                [(Phi _ inputs _)
                  (set! any-phi? true)
                  (compiler-live-phi-out-add-inputs!
                    (& inputs)
                    ids
                    phi-out
                    phi-out-starts)]
                [_ unit])))]))
    any-phi?))

(define (compiler-live-block-graph-fill-successors-from-array!
  [blocks : (& (__tl_dyn-array CompilerLiveBlock))]
  [ids : (& ids live_label_map.Map)]
  [successors : (&mut successors (__tl_dyn-array CompilerLiveIndexVec))]) : unit
  (for [index
    (iterator.range
      0
      (array-length (owned_view.compiler-owned-reference-shared-view blocks)))]
    (let
      [block : CompilerLiveBlock
        (compiler-live-array-element-shared-view
          (owned_view.compiler-owned-reference-shared-view blocks)
          index)]
      (set!
        (array-ref successors index)
        (compiler-live-label-set-to-index-vec (& block.successors) ids))
      unit)))

(define (compiler-live-block-graph-build-from-array
  [blocks : (__tl_dyn-array CompilerLiveBlock)]) : CompilerLiveBlockGraph
  (let
    [count : i64 (array-length blocks)]
    [successors : (__tl_dyn-array CompilerLiveIndexVec)
      (__tl_make-array CompilerLiveIndexVec count)]
    [ids : live_label_map.Map (live_label_map.with-capacity (+ (* count 2) 1))]
    (for [i (iterator.range 0 count)]
      (let
        [block : CompilerLiveBlock
          (compiler-live-array-element-shared-view blocks i)]
        [_inserted : bool
          (live_label_map.insert-if-absent-ref! (&mut ids) block.label i)]
        unit))
    (compiler-live-block-graph-fill-successors-from-array!
      (& blocks)
      (& ids)
      (&mut successors))
    (CompilerLiveBlockGraph
      ids
      blocks
      (compiler-live-shared-view successors)
      (compiler-live-predecessors-build (& successors)))))

(define (compiler-live-function-graph-build
  [seq : ir.CompilerIrBlockSeq]
  [vars : i64]
  [edge-precise? : bool]) : CompilerLiveFunctionGraphBuild
  (let
    [starts : (__tl_dyn-array CompilerLiveTransferStarts)
      (__tl_make-array
        CompilerLiveTransferStarts
        (ir.compiler-ir-block-seq-count seq))]
    [graph : CompilerLiveBlockGraph
      (compiler-live-block-graph-build-from-array
        (compiler-live-build-block-array-with
          (& seq)
          vars
          edge-precise?
          (&mut starts)))]
    (CompilerLiveFunctionGraphBuild seq graph starts)))

(define (compiler-live-fill-instr-after-graph-seq!
  [ir-blocks : ir.CompilerIrBlockSeq]
  [blocks : (__tl_dyn-array CompilerLiveBlock)]
  [word-count : i64]
  [edge-precise? : bool]) : unit
  (let
    [count : i64
      (compiler-live-set-min
        (ir.compiler-ir-block-seq-count ir-blocks)
        (array-length blocks))]
    [words : (__tl_dyn-array i64) (__tl_make-array i64 word-count)]
    (for [i (iterator.range 0 count)]
      (set!
        (array-ref blocks i)
        (compiler-live-fill-instr-after-block
          (ir.compiler-ir-block-seq-borrow ir-blocks i)
          (compiler-live-array-element-shared-view blocks i)
          (& words)
          edge-precise?)))))

(define (compiler-live-fixpoint
  [graph : CompilerLiveBlockGraph]
  [word-count : i64]
  [starts : (& (__tl_dyn-array CompilerLiveTransferStarts))]) : CompilerLiveBlockGraph
  (let
    [blocks : (__tl_dyn-array CompilerLiveBlock)
      (compiler-live-shared-view graph.blocks)]
    [pending : CompilerLiveWorklist
      (compiler-live-worklist-new (array-length graph.blocks))]
    [words : (__tl_dyn-array i64) (__tl_make-array i64 word-count)]
    [words-data : (MutPtr i64)
      (unsafe
        (__tl_array-data words))]
    [done : bool false]
    (while (not done)
      (let
        [index : i64 (compiler-live-worklist-pick! (&mut pending))]
        (if (< index 0)
          (set! done true)
          (let
            [block : CompilerLiveBlock
              (compiler-live-array-element-shared-view blocks index)]
            [updated : CompilerLiveBlock
              (compiler-live-recompute-block-graph
                (compiler-live-shared-view block)
                (& graph)
                index
                (& words)
                words-data
                (CompilerLiveTransferStarts
                  (array-ref starts index).uses
                  (array-ref starts index).defs))]
            (unless
              (compiler-live-block-liveness-eq? (& block) (& updated))
              (set! (array-ref blocks index) updated)
              (compiler-live-worklist-enqueue-predecessors!
                (& graph)
                index
                (&mut pending)))))))
    graph))