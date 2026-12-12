;; One executable path contribution is headed by a path relocation, then
;; pc - ., location pairs. Both producers use the same fields and alignments.
;; Only base .text has been relaxed here. Its local PCs can move together
;; at link time, never individually. Other sections still have symbolic fields.
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_symbols as sym)
(import compiler_object_layout as layout)
(import native_link_manifest_types as native)
(import native_link_manifest_windows_imports as win)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.leb128)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)

;; Require the original local label minus dot with no adjustment. Keeping
;; the first two fields unchanged leaves both RELA and COFF addends to the
;; normal resolver, including COFF's four-byte bias.
(define (target [f : (& asm.Field)] [fragment : i64] [delta : i64]) : i64
  (if (and
    (= f.fragment fragment)
    (= f.delta delta)
    (= f.width 4)
    (= f.end-distance 0)
    (= f.got-type 9)
    (match f.intent
      [(Absolute) true]
      [_ false])
    (= f.expression.negative -2)
    (= f.expression.constant 0)
    (string.eq (& f.expression.modifier) ""))
    f.expression.positive
    -1))

(define (local? [s : (& sym.Symbol)] [section : i64]) : bool
  (and
    (>= section 0)
    (= s.position.section section)
    (not s.is-alias)
    (<= s.binding 0)
    (= s.common-align 0)))

(define (path?
  [image : (& img asm.Image)]
  [s : (& asm.Section)]
  [section : i64]) : bool
  (let
    [id (target (& (array-ref s.fixups.slots 0)) 1 4)]
    (when (< id 0) (return false))
    (let
      [path (& (array-ref image.table.entries.slots id))]
      [head
        (sym.lookup
          (& image.table)
          (& (cat.str-cat ".L_tl_abort_head" (& path.name))))]
      (unless
        (and
          (>= head 0)
          (local? (& (array-ref image.table.entries.slots head)) section)
          (string.is-string-prefix-at (& path.name) ".L_tl_abort_path_l" 0)
          (local?
            path
            (asm.section-index
              image
              (if image.coff
                ".rdata"
                ".rodata.str1.1"))))
        (return false))
      (if image.coff
        (and
          (= s.flags 0)
          (string.eq (& s.name) (& (cat.str-cat ".rdata$TLAS" (& path.name)))))
        (let
          [key (sym.lookup (& image.table) (& s.link-name))]
          (and
            (= s.flags 130)
            (string.eq (& s.name) "tl_abort_sites")
            (string.eq
              (& s.link-name)
              (& (cat.str-cat ".L_tl_abort_key" (& path.name))))
            (>= key 0)
            (local? (& (array-ref image.table.entries.slots key)) 0)))))))

;; Tag 3, path - ., first PC - ., line<<7 | column, count of following
;; pairs. Each pair is two signed LEBs relative to the preceding row. The
;; order is significant even for duplicate PCs. Never narrow a coordinate.
(define (encode!
  [image : (& img asm.Image)]
  [s : (& sec asm.Section)]
  [section : i64]
  [out : (&mut buf.ByteBufBuilder)]) : bool
  (let
    [n s.runs.len]
    [text (& (array-ref image.items.slots 0))]
    [prev : i64 0]
    [loc : i64 0]
    (unless
      (and
        (>= n 3)
        (< n (/ layout.compiler-object-max-file-size 8))
        (< text.group 0)
        (< s.group 0)
        (= s.ty 1)
        (= s.alignment 4)
        (= s.entry-size 0)
        (= s.raw.len (* 8 (+ n 1)))
        (= s.fixups.len (+ n 1))
        (= (le.read-u32 (& s.raw.slots) 0) 1)
        (= s.start (* 8 n))
        (path? image s section))
      (return false))
    (set! (deref out) (buf.byte-buf-builder-with-capacity s.raw.len))
    (le.push-u32! out 3)
    (le.push-u64! out 0)
    (for [i (iterator.range 0 n)]
      (let
        [run (& (array-ref s.runs.slots i))]
        [id
          (target
            (& (array-ref s.fixups.slots (+ i 1)))
            (+ i 1)
            (if (= i 0)
              8
              0))]
        [value (le.read-u32 (& s.raw.slots) (+ 12 (* 8 i)))]
        [col (bit-and value 4095)]
        [next (bit-or (shl (shr value 12) 7) col)]
        (unless
          (and
            (>= id 0)
            (< col 128)
            (match run.tail
              [(Align 4 0 0) true]
              [_ false])
            (=
              (+ run.start run.count)
              (if (= i 0)
                0
                (* 8 (+ i 1)))))
          (return false))
        (let
          [label (& (array-ref image.table.entries.slots id))]
          (unless
            (and
              (local? label 0)
              (>= label.position.delta 5)
              (=
                (array-ref
                  text.raw.slots
                  (+
                    (array-ref text.runs.slots label.position.fragment).start
                    (- label.position.delta 5)))
                0xe8)
              (or
                (string.eq (& label.name) ".L")
                (string.is-string-prefix-at
                  (& label.name)
                  ".L_tl_abort_site_"
                  0)))
            (return false))
          (let
            [pc (asm.label-address text (& label.position))]
            (if (= i 0)
              (begin
                (le.push-u32! out next)
                (le.push-u32! out (- n 1)))
              (begin
                (leb128.push-signed! out (- pc prev))
                (leb128.push-signed! out (- next loc))))
            (set! prev pc)
            (set! loc next)))))
    (while (!= (bit-and out.len 3) 0)
      (buf.byte-buf-builder-push out 0))
    (< out.len s.raw.len)))

(define (points-into?
  [table : (& sym.Table)]
  [packed : (& (__tl_dyn-array buf.ByteBufBuilder))]
  [id : i64]) : bool
  (when (< id 0) (return false))
  (let
    [section (array-ref table.entries.slots id).position.section]
    (and (>= section 0) (> (array-ref (deref packed) section).len 0))))

(define (references?
  [table : (& sym.Table)]
  [packed : (& (__tl_dyn-array buf.ByteBufBuilder))]
  [expr : (& sym.Expression)]) : bool
  (or
    (points-into? table packed expr.positive)
    (points-into? table packed expr.negative)))

;; No symbol, alias or reference can observe a moved field. Only run this
;; check on a marked image with enough actual savings to pay for its reader.
;; A live unknown external could still select a host library at link time.
(define (private?
  [image : (& img asm.Image)]
  [packed : (& (__tl_dyn-array buf.ByteBufBuilder))]) : bool
  (let
    [table (& image.table)]
    [imports
      (if image.coff
        (win.windows-system-imports)
        (__tl_make-array native.SystemImport 0))]
    (for [i (iterator.range 0 table.entries.len)]
      (let
        [s (& (array-ref table.entries.slots i))]
        (when
          (and (< s.position.section 0) (= s.common-align 0))
          (if image.coff
            (unless
              (any? [item (& imports)]
                (string.eq (& item.symbol) (& s.name)))
              (return false))
            (unless
              (or
                (string.eq (& s.name) "__start_tl_abort_sites")
                (string.eq (& s.name) "__stop_tl_abort_sites")
                (string.eq (& s.name) "_GLOBAL_OFFSET_TABLE_"))
              (return false))))
        (when
          (points-into? table packed i)
          (unless
            (and
              (local? s s.position.section)
              (= s.position.fragment 1)
              (= s.position.delta 0)
              (or
                (string.eq (& s.name) ".L_tl_abort_table")
                (string.is-string-prefix-at
                  (& s.name)
                  ".L_tl_abort_head.L_tl_abort_path_l"
                  0)))
            (return false)))
        (when
          (or
            (and s.is-alias (references? table packed (& s.alias)))
            (references? table packed (& s.size))
            (and
              (>= s.size-origin.section 0)
              (> (array-ref (deref packed) s.size-origin.section).len 0)))
          (return false))))
    (for [i (iterator.range 0 image.items.len)]
      (let
        [s (& (array-ref image.items.slots i))]
        (when
          (or
            (points-into? table packed s.group)
            (points-into? table packed (sym.lookup table (& s.link-name))))
          (return false))
        (for [f (iterator.range 0 s.fixups.len)]
          (when
            (references?
              table
              packed
              (& (array-ref s.fixups.slots f).expression))
            (return false)))
        (for [r (iterator.range 0 s.runs.len)]
          (match (& (array-ref s.runs.slots r).tail)
            [(Branch _ id _)
              (when (points-into? table packed id) (return false))]
            [_ unit]))))
    true))

(define (pack! [image : (&mut img asm.Image)]) : bool
  (let
    [packed (__tl_make-array buf.ByteBufBuilder image.items.len)]
    [saved : i64 0]
    (for [i (iterator.range 0 image.items.len)]
      (let
        [s (& (array-ref image.items.slots i))]
        (when
          (and
            (if image.coff
              (string.is-string-prefix-at (& s.name) ".rdata$TLAS." 0)
              (string.eq (& s.name) "tl_abort_sites"))
            (encode! image s i (&mut (array-ref packed i))))
          (+= saved (- s.raw.len (array-ref packed i).len))
          (continue))
        (set! (array-ref packed i).len 0)))
    ;; The decoder can push text across a page boundary even when the
    ;; shorter table fits on its old page. Require a whole ELF page or PE
    ;; file-alignment unit back before committing either change.
    (unless
      (and
        (>=
          saved
          (if image.coff
            512
            4096))
        (private? image (& packed)))
      (return false))
    (for [i (iterator.range 1 image.items.len)]
      (when
        (> (array-ref packed i).len 0)
        (let
          [s (&mut (array-ref image.items.slots i))]
          (set!
            s.raw
            (replace! (array-ref packed i) (buf.byte-buf-builder-new)))
          (set! s.start 0)
          (set! s.runs.len 1)
          (set! s.fixups.len 2))))
    true))

;; The two private markers delimit whole runs, from the jne bypass through
;; the jmp to the common length calculation. Never infer support from the
;; presence of an old lookup symbol or from the shape of the rows alone.
;; The base text section is always first. The reader and every path section
;; are still unrelaxed; the caller will lay them out once in the normal way.
(define (after-text! [image : (&mut img asm.Image)] [archive? : bool]) : unit
  (let
    [start (sym.lookup (& image.table) ".L_tl_abort_delta_v1")]
    (when (< start 0) (return unit))
    (let
      [end (sym.lookup (& image.table) ".L_tl_abort_delta_end")]
      [lookup (sym.lookup (& image.table) "tl_abort_lookup")]
      [length (sym.lookup (& image.table) ".L_tl_abort_length")]
      [id (array-ref image.table.entries.slots start).position.section]
      (when (or (< end 0) (< lookup 0) (< length 0) (<= id 0)) (return unit))
      (let
        [a (array-ref image.table.entries.slots start).position]
        [b (array-ref image.table.entries.slots end).position]
        [s (& (array-ref image.items.slots id))]
        (unless
          (and
            (= b.section id)
            (= a.delta 0)
            (= b.delta 0)
            (< a.fragment b.fragment)
            (<= b.fragment s.runs.len)
            (= (array-ref image.table.entries.slots length).position.section id)
            (match (array-ref s.runs.slots a.fragment).tail
              [(Branch 0x75 to 0) (= to end)]
              [_ false])
            (match (array-ref s.runs.slots (- b.fragment 1)).tail
              [(Branch 0xeb to 0) (= to length)]
              [_ false])
            (= s.group lookup)
            (not (array-ref image.table.entries.slots lookup).is-alias)
            (= (array-ref image.table.entries.slots lookup).position.section id)
            (= (array-ref image.table.entries.slots lookup).binding 1)
            (if image.coff
              (= s.entry-size 2)
              (= s.flags 518)))
          (return unit)))
      (let
        [first (array-ref image.table.entries.slots start).position.fragment]
        [past (array-ref image.table.entries.slots end).position.fragment]
        [used (and (not archive?) (pack! image))]
        [reader (&mut (array-ref image.items.slots id))]
        ;; A competing old COMDAT must never win a packed executable's
        ;; lookup. Keep Win64's associative unwind records on their leader.
        (cond
          [(not used)
            (for [i (iterator.range first past)]
              (set!
                (array-ref reader.runs.slots i)
                (asm.Fragment 0 0 (Fixed) 0 0)))]
          [image.coff (set! reader.entry-size 1)]
          [else
            (set! reader.group -1)
            (set! reader.flags 6)])))))