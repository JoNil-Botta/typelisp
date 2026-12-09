(import stdlib.iterator)

;; Each fragment is a run of fixed bytes ending at a layout decision. Labels
;; and fixups within the run retain a fragment index and an intra-run offset.
(import compiler_linux_asm_symbols as sym)
(import compiler_x64_encode as x64)
(import compiler_x64_encode_bytes as enc)
(import stdlib.arena)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as section_map)
(import compiler_object_layout as object_layout)
(import compiler_object as obj)
(import compiler_object_linux_sections as linux)

(defenum Tail
  (Fixed)
  (Fill i64 i64)
  (Align i64 i64 i64)
  (Branch i64 i64 i64))

(defstruct Fragment
  (start i64)
  (count i64)
  (tail Tail)
  (address i64)
  (length i64))

(import (vector.vector Fragment core) as fragments)

(defstruct Field
  (fragment i64)
  (delta i64)
  (width i64)
  (end-distance i64)
  (got-type i64)
  (intent enc.X64RelocationIntent)
  (expression sym.Expression))

(import (vector.vector Field core) as fields)

(defenum RelaTarget
  (Named i64)
  (SectionAddress i64)
  (AbsoluteZero))

(defstruct Rela
  (offset i64)
  (target RelaTarget)
  (ty i64)
  (addend i64)
  ;; COFF REL32 covers both direct branches and RIP-relative memory operands.
  (branch bool))

(import (vector.vector Rela core) as relas)

(defstruct Section
  (name String)
  (ty i64)
  (flags i64)
  (entry-size i64)
  (group i64)
  (link-name String)
  (alignment i64)
  (raw buf.ByteBufBuilder)
  (start i64)
  (runs fragments.Vec)
  (fixups fields.Vec)
  (relocations relas.Vec)
  (size i64))

(import (vector.vector Section core) as sections)

(define (new-section
  [name : String]
  [ty : i64]
  [flags : i64]
  [entry-size : i64]
  [group : i64]
  [link-name : String]) : Section
  (Section
    name
    ty
    flags
    entry-size
    group
    link-name
    1
    (buf.byte-buf-builder-new)
    0
    (fragments.new)
    (fields.new)
    (relas.new)
    0))

(define (position [section : (& Section)] [id : i64]) : sym.Position
  (sym.Position id section.runs.len (- section.raw.len section.start)))

(define (end-run! [s : (&mut run Section)] [tail : Tail] [length : i64]) : unit
  (fragments.push-ref!
    (&mut s.runs)
    (Fragment s.start (- s.raw.len s.start) tail 0 length))
  (set! s.start s.raw.len))

(defenum Status
  (Ok unit)
  (Err String))

(define (gotpcrel-type
  [out : (& buf.ByteBufBuilder)]
  [start : i64]
  [field : i64]) : i64
  ;; The linker may rewrite a RIP-relative MOV or indirect CALL/JMP only
  ;; when the relocation identifies a matching instruction encoding.
  (let
    [rex
      (and
        (>= (array-ref out.slots start) 0x40)
        (<= (array-ref out.slots start) 0x4f))]
    [op
      (+
        start
        (if rex
          1
          0))]
    (if (and
      (= field (+ op 2))
      (or
        (= (array-ref out.slots op) 0x8b)
        (and
          (= (array-ref out.slots op) 0xff)
          (or
            (= (array-ref out.slots (+ op 1)) 0x15)
            (= (array-ref out.slots (+ op 1)) 0x25)))))
      (if rex
        42
        41)
      9)))

(define (instruction!
  [s : (&mut run Section)]
  [table : (&mut sym.Table)]
  [line : (& str)]
  [scratch : arena.Arena]) : Status
  (when (= s.ty 8) (return (Err "instruction in NOBITS section")))
  (let
    [start s.raw.len]
    [instruction : enc.X64EncodedInstruction
      (try (x64.x64-encode-instruction! (&mut s.raw) line (Near) scratch))]
    [i : i64 0]
    (while (< i instruction.fixup-count)
      (let
        [f (& (array-ref instruction.fixups i))]
        [expr (try (sym.parse-expression! table (& f.expression)))]
        [branch
          (match f.intent
            [(BranchRelative) true]
            [_ false])]
        [opcode (cast (array-ref s.raw.slots start) : i64)]
        (when
          (and
            branch
            (= f.width 4)
            (or (= opcode 0xe9) (= opcode 0x0f))
            (>= expr.positive 0)
            (= expr.negative -1)
            (string.eq (& expr.modifier) ""))
          (let
            [short-op
              (if (= opcode 0xe9)
                0xeb
                (- (cast (array-ref s.raw.slots (+ start 1)) : i64) 16))]
            (set! s.raw.len start)
            (end-run! s (Branch short-op expr.positive expr.constant) 2)
            (return (Ok unit))))
        (fields.push-ref!
          (&mut s.fixups)
          (Field
            s.runs.len
            (- f.field-offset s.start)
            f.width
            (- f.instruction-end f.field-offset)
            (if (string.eq (& expr.modifier) "GOTPCREL")
              (gotpcrel-type (& s.raw) start f.field-offset)
              9)
            (match f.intent
              [(Absolute) (Absolute)]
              [(SignedAbsolute) (SignedAbsolute)]
              [(PcRelative) (PcRelative)]
              [(BranchRelative) (BranchRelative)])
            expr)))
      (+= i 1))
    (Ok unit)))

(define (alignment!
  [s : (&mut run Section)]
  [alignment : i64]
  [fill : i64]
  [maximum : i64]) : Status
  (unless
    (and
      (object_layout.compiler-object-layout-valid-align? alignment)
      (<= alignment object_layout.compiler-object-max-file-size))
    (return (Err "alignment must be a power of two")))
  (when (> alignment s.alignment) (set! s.alignment alignment))
  (end-run! s (Align alignment fill maximum) 0)
  (Ok unit))

(define (assign-addresses! [s : (&mut run Section)] [align? : bool]) : Status
  (let
    [i : i64 0]
    [at : i64 0]
    (while (< i s.runs.len)
      (let
        [f : (&mut run Fragment) (&mut (array-ref s.runs.slots i))]
        (set! f.address at)
        (when
          (> f.count (- object_layout.compiler-object-max-file-size at))
          (return (Err "section exceeds size limit")))
        (+= at f.count)
        (match f.tail
          [(Align alignment _ maximum)
            (let
              [pad
                (if align?
                  (bit-and (- 0 at) (- alignment 1))
                  0)]
              (set!
                f.length
                (if (and (> maximum 0) (> pad maximum))
                  0
                  pad)))]
          [_ unit])
        (when
          (> f.length (- object_layout.compiler-object-max-file-size at))
          (return (Err "section exceeds size limit")))
        (+= at f.length))
      (+= i 1))
    (set! s.size at)
    (Ok unit)))

(define (label-address [s : (& Section)] [pos : (& sym.Position)]) : i64
  (+ (array-ref s.runs.slots pos.fragment).address pos.delta))

(define (promote-branches!
  [s : (&mut run Section)]
  [id : i64]
  [table : (& entry sym.Table)]) : bool
  (let
    [i : i64 0]
    [changed false]
    (while (< i s.runs.len)
      (let
        [f (array-ref s.runs.slots i)]
        (when
          (= f.length 2)
          (match f.tail
            [(Branch opcode target addend)
              (let
                [symbol : (& entry sym.Symbol)
                  (& (array-ref table.entries.slots target))]
                (when
                  (or
                    symbol.is-alias
                    (!= symbol.position.section id)
                    (= symbol.binding 2)
                    (not
                      (enc.signed-fit?
                        (-
                          (+ (label-address s (& symbol.position)) addend)
                          (+ f.address (+ f.count 2)))
                        1)))
                  (set!
                    (array-ref s.runs.slots i).length
                    (if (= opcode 0xeb)
                      5
                      6))
                  (set! changed true)))]
            [_ unit])))
      (+= i 1))
    changed))

(define (relax!
  [s : (&mut run Section)]
  [id : i64]
  [table : (& entry sym.Table)]) : Status
  (end-run! s (Fixed) 0)
  ;; First widen branches that fail even without padding. Intervening
  ;; alignments are unstable until those mandatory promotions have settled.
  (try (assign-addresses! s false))
  (while (promote-branches! s id table)
    (try (assign-addresses! s false)))
  (try (assign-addresses! s true))
  (while (promote-branches! s id table)
    (try (assign-addresses! s true)))
  (Ok unit))

(define (emit-le! [out : (&mut buf.ByteBufBuilder)] [value : i64] [width : i64]) : unit
  (let
    [i : i64 0]
    (while (< i width)
      (buf.byte-buf-builder-push out (byte_le.byte-le-byte value (* i 8)))
      (+= i 1))))

(define (nops! [out : (&mut buf.ByteBufBuilder)] [length : i64]) : unit
  ;; Intel-recommended NOP encodings, with operand-size and segment
  ;; prefixes for the 9- through 11-byte forms used by GNU as.
  (let
    [n length]
    (while (> n 0)
      (let
        [width
          (if (> n 11)
            (+ 1 (% (- n 1) 11))
            n)]
        (cond
          [(= width 1) (emit-le! out 0x90 1)]
          [(= width 2) (emit-le! out 0x9066 2)]
          [(= width 3) (emit-le! out 0x001f0f 3)]
          [(= width 4) (emit-le! out 0x00401f0f 4)]
          [(= width 5) (emit-le! out 0x441f0f 5)]
          [(= width 6) (emit-le! out 0x441f0f66 6)]
          [(= width 7) (emit-le! out 0x801f0f 7)]
          [else
            (when (>= width 9) (emit-le! out 0x66 1))
            (when (= width 11) (emit-le! out 0x66 1))
            (when (>= width 10) (emit-le! out 0x2e 1))
            (emit-le! out 0x841f0f 8)])
        (-= n width)))))

(define (materialize!
  [s : (&mut run Section)]
  [id : i64]
  [table : (& entry sym.Table)]) : buf.ByteBufBuilder
  (when (= s.ty 8) (return (buf.byte-buf-builder-new)))
  (let
    [out (buf.byte-buf-builder-with-capacity s.size)]
    [i : i64 0]
    (while (< i s.runs.len)
      (let
        [f (array-ref s.runs.slots i)]
        (buf.byte-buf-builder-append-array-range
          (&mut out)
          (& s.raw.slots)
          f.start
          f.count)
        (match f.tail
          [(Fixed) unit]
          [(or (Align _ fill _) (Fill _ fill))
            (if (= fill -1)
              (nops! (&mut out) f.length)
              (let
                [j : i64 0]
                (while (< j f.length)
                  (buf.byte-buf-builder-push (&mut out) (cast fill : u8))
                  (+= j 1))))]
          [(Branch opcode target addend)
            (let
              [width : i64
                (if (= f.length 2)
                  1
                  4)]
              [symbol : (& entry sym.Symbol)
                (& (array-ref table.entries.slots target))]
              (cond
                [(= width 1) (emit-le! (&mut out) opcode 1)]
                [(= opcode 0xeb) (emit-le! (&mut out) 0xe9 1)]
                [else
                  (emit-le! (&mut out) 0x0f 1)
                  (emit-le! (&mut out) (+ opcode 16) 1)])
              (if (and
                (not symbol.is-alias)
                (= symbol.position.section id)
                (!= symbol.binding 2))
                (emit-le!
                  (&mut out)
                  (-
                    (+ (label-address s (& symbol.position)) addend)
                    (+ out.len width))
                  width)
                (begin
                  (fields.push-ref!
                    (&mut s.fixups)
                    (Field
                      i
                      (- out.len f.address)
                      width
                      width
                      9
                      (BranchRelative)
                      (sym.Expression target -1 addend "")))
                  (emit-le! (&mut out) 0 width))))]))
      (+= i 1))
    out))

(defstruct Image
  (table sym.Table)
  (items sections.Vec)
  (current i64)
  (index section_map.Map)
  (coff bool))

(define (new-image) : Image
  (let
    [items (sections.new)]
    [index (section_map.new)]
    [roles : (Array obj.CompilerObjectSectionKind 4)
      (array (Text) (Data) (Rodata) (Bss))]
    [i : i64 0]
    (while (< i 4)
      (let
        [role (array-ref roles i)]
        [name (linux.base-name role)]
        (section_map.insert-ref!
          (&mut index)
          (string.copy (& name))
          (obj.compiler-object-role-id role).value)
        (match (linux.base-format role)
          [(Elf ty flags)
            (sections.push-ref!
              (&mut items)
              (new-section name ty flags 0 -1 ""))]
          [_ unit]))
      (+= i 1))
    (Image (sym.new-table) items 0 index false)))

(define (new-coff-image) : Image
  (let
    [image (Image (sym.new-table) (sections.new) 0 (section_map.new) true)]
    (for [i (iterator.range 0 3)]
      (let
        [name : String
          (match i
            [0 ".text"]
            [1 ".data"]
            [_ ".bss"])]
        [section
          (new-section
            (string.copy (& name))
            (if (= i 2)
              8
              1)
            (if (= i 0)
              4
              1)
            0
            -1
            "")]
        (set! section.alignment 4)
        (section_map.insert-ref! (&mut image.index) name i)
        (sections.push-ref! (&mut image.items) section)))
    image))

(define (section-spec [s : (& Section)] [id : i64]) : obj.CompilerObjectSectionSpec
  (obj.CompilerObjectSectionSpec
    (obj.CompilerObjectSectionId id)
    id
    (string.copy (& s.name))
    s.alignment
    (if (= s.ty 8)
      (ZeroFill s.size)
      (Initialized))
    (Elf s.ty s.flags)))

(define (section-index [image : (& Image)] [key : (& str)]) : i64
  (section_map.lookup-value-or
    (section_map.get-borrowed (& image.index) key)
    -1))

(define (reserve-bss!
  [image : (&mut img Image)]
  [id : i64]
  [size : i64]
  [align : i64]) : Status
  (let
    [bss (section-index image ".bss")]
    [s : (&mut img Section) (&mut (array-ref image.items.slots bss))]
    (try (alignment! s align 0 0))
    (set! (array-ref image.table.entries.slots id).position (position s bss))
    (end-run! s (Fill size 0) size)
    (Ok unit)))

(define (select-section!
  [image : (&mut img Image)]
  [name : (& str)]
  [ty : i64]
  [flags : i64]
  [entry-size : i64]
  [group : i64]
  [link-name : (& str)]) : Status
  (unless
    (object_layout.compiler-object-layout-name-valid? name)
    (return (Err "invalid assembly section name")))
  (let
    [simple (and (< group 0) (string.eq link-name ""))]
    [key
      (if simple
        ""
        (str_cat.str-cat
          (string.copy name)
          "|"
          (string.int->string group)
          "|"
          (string.copy link-name)))]
    [i
      (if simple
        (section-index image name)
        (section-index image (& key)))]
    (when
      (>= i 0)
      (let
        [s : (& img Section) (& (array-ref image.items.slots i))]
        (when
          (and
            (> ty 0)
            (or (!= ty s.ty) (!= flags s.flags) (!= entry-size s.entry-size)))
          (return (Err "section redeclared with different attributes"))))
      (set! image.current i)
      (return (Ok unit)))
    (set! image.current image.items.len)
    (section_map.insert-ref!
      (&mut image.index)
      (if simple
        (string.copy name)
        key)
      image.current)
    (sections.push-ref!
      (&mut image.items)
      (new-section
        (string.copy name)
        (if (= ty 0)
          1
          ty)
        flags
        entry-size
        group
        (string.copy link-name)))
    (Ok unit)))

(define (emit-data-expr!
  [s : (&mut Section)]
  [expr : sym.Expression]
  [width : i64]
  [rva : bool]) : Status
  (unless
    (or (= width 1) (= width 2) (= width 4) (= width 8))
    (return (Err "invalid data field width")))
  (when
    rva
    (unless
      (and
        (= width 4)
        (>= expr.positive 0)
        (= expr.negative -1)
        (string.eq (& expr.modifier) ""))
      (return (Err "expected RVA symbol")))
    (set! expr.modifier "IMGREL"))
  (if (and (= expr.positive -1) (= expr.negative -1))
    (if (= s.ty 8)
      (if (= expr.constant 0)
        (end-run! s (Fill width 0) width)
        (return (Err "nonzero data in NOBITS section")))
      (emit-le! (&mut s.raw) expr.constant width))
    (begin
      (when (= s.ty 8) (return (Err "relocation in NOBITS section")))
      (fields.push-ref!
        (&mut s.fixups)
        (Field s.runs.len (- s.raw.len s.start) width 0 9 (Absolute) expr))
      (emit-le! (&mut s.raw) 0 width)))
  (Ok unit))

(define (data-field!
  [s : (&mut Section)]
  [table : (&mut sym.Table)]
  [text : (& str)]
  [start : i64]
  [end : i64]
  [width : i64]
  [rva : bool]) : Status
  (emit-data-expr!
    s
    (try (sym.parse-expression-range! table text start end))
    width
    rva))

(define (add-rela!
  [s : (&mut Section)]
  [offset : i64]
  [target : RelaTarget]
  [ty : i64]
  [addend : i64]) : unit
  (relas.push-ref! (&mut s.relocations) (Rela offset target ty addend false)))

(define (append-generated! [image : (&mut Image)] [s : Section]) : Status
  (when
    (>= (section-index image (& s.name)) 0)
    (return
      (Err
        (str_cat.str-cat
          "generated section already defined: "
          (string.copy (& s.name))))))
  (section_map.insert-ref!
    (&mut image.index)
    (string.copy (& s.name))
    image.items.len)
  (end-run! (&mut s) (Fixed) 0)
  (try (assign-addresses! (&mut s) true))
  (sections.push-ref! (&mut image.items) s)
  (Ok unit))

(define sht-progbits : i64
  1)
(define sht-nobits : i64
  8)
(define shf-write : i64
  1)
(define shf-alloc : i64
  2)
(define shf-execinstr : i64
  4)
(define shf-merge : i64
  16)
(define shf-strings : i64
  32)
(define shf-link-order : i64
  128)
(define shf-group : i64
  512)
(define shf-tls : i64
  1024)
(define coff-flag-ro : i64
  0)
(define coff-flag-rw : i64
  1)
(define coff-flag-exec : i64
  4)
(define coff-comdat-none : i64
  0)
(define coff-comdat-one-only : i64
  1)
(define coff-comdat-discard : i64
  2)
(define coff-comdat-associative : i64
  5)
(define branch-jmp-short : i64
  0xeb)

(define (branch-jcc-short [cc : i64]) : i64
  (+ 0x70 cc))

(define (current-section-mut [image : (&mut img Image)]) : (&mut img Section)
  (&mut (array-ref image.items.slots image.current)))

(define (current-position [image : (& Image)]) : sym.Position
  (position (& (array-ref image.items.slots image.current)) image.current))

(define (emit-encoded! [s : (&mut run Section)] [encoded : (& enc.Encoding)]) : Status
  (when (= s.ty 8) (return (Err "instruction in NOBITS section")))
  (unless encoded.valid (return (Err "invalid x86-64 instruction encoding")))
  (when
    (!= encoded.fixup-count 0)
    (return (Err "encoded instruction requires fixups")))
  (for [i (iterator.range 0 encoded.length)]
    (buf.byte-buf-builder-push (&mut s.raw) (array-ref encoded.bytes i)))
  (Ok unit))

(define (emit-encoded-bytes!
  [s : (&mut run Section)]
  [encoded : (& e enc.Encoding)]
  [fixups : (& (Slice sym.Expression))]) : Status
  (when (= s.ty 8) (return (Err "instruction in NOBITS section")))
  (unless encoded.valid (return (Err "invalid x86-64 instruction encoding")))
  (when
    (!= (length fixups) encoded.fixup-count)
    (return (Err "encoded instruction fixup count mismatch")))
  (let
    [start s.raw.len]
    (for [i (iterator.range 0 encoded.length)]
      (buf.byte-buf-builder-push (&mut s.raw) (array-ref encoded.bytes i)))
    (for [i (iterator.range 0 encoded.fixup-count)]
      (let
        [f : (& e enc.X64Fixup) (& (array-ref encoded.fixups i))]
        [expr (sym.clone-expression (& (array-ref fixups i)))]
        [field-offset (+ start f.field-offset)]
        (fields.push-ref!
          (&mut s.fixups)
          (Field
            s.runs.len
            (- field-offset s.start)
            f.width
            (- encoded.length f.field-offset)
            (if (string.eq (& expr.modifier) "GOTPCREL")
              (gotpcrel-type (& s.raw) start field-offset)
              9)
            (match f.intent
              [(Absolute) (Absolute)]
              [(SignedAbsolute) (SignedAbsolute)]
              [(PcRelative) (PcRelative)]
              [(BranchRelative) (BranchRelative)])
            expr))))
    (Ok unit)))

(define (emit-branch-direct!
  [s : (&mut run Section)]
  [short-op : i64]
  [target : i64]
  [addend : i64]) : Status
  (when (= s.ty 8) (return (Err "instruction in NOBITS section")))
  (unless
    (and
      (>= target 0)
      (or (= short-op 0xeb) (and (>= short-op 0x70) (<= short-op 0x7f))))
    (return (Err "invalid direct branch")))
  (end-run! s (Branch short-op target addend) 2)
  (Ok unit))

(define (define-label-id! [image : (&mut Image)] [id : i64]) : Status
  (when
    (or (< id 0) (>= id image.table.entries.len))
    (return (Err "invalid assembly label")))
  (let
    [pos (current-position image)]
    (when
      (>= (array-ref image.table.entries.slots id).position.section 0)
      (return
        (Err
          (str_cat.str-cat
            "duplicate assembly label: "
            (string.copy (& (array-ref image.table.entries.slots id).name))))))
    (set! (array-ref image.table.entries.slots id).position pos)
    (Ok unit)))

(define (set-symbol-size-here!
  [image : (&mut Image)]
  [id : i64]
  [size : sym.Expression]) : unit
  (let
    [pos (current-position image)]
    (sym.set-size! (&mut image.table) id size pos)))

(define (set-symbol-alias-here!
  [image : (&mut Image)]
  [id : i64]
  [alias : sym.Expression]) : unit
  (let
    [pos (current-position image)]
    (sym.set-alias! (&mut image.table) id alias pos)))

(define (define-common!
  [image : (&mut Image)]
  [id : i64]
  [size : i64]
  [align : i64]) : Status
  (when
    (or (< id 0) (>= id image.table.entries.len))
    (return (Err "invalid symbol name")))
  (let
    [actual-size size]
    (when
      image.coff
      (when
        (or (> align 32) (> actual-size 0xffffffff))
        (return (Err "invalid COFF common symbol extent or alignment")))
      (when (< actual-size align) (set! actual-size align)))
    (unless
      (and (>= actual-size 0) (> align 0) (= 0 (bit-and align (- align 1))))
      (return (Err "invalid common allocation")))
    (if (= (array-ref image.table.entries.slots id).binding 0)
      (try (reserve-bss! image id actual-size align))
      (set! (array-ref image.table.entries.slots id).common-align align))
    (set! (array-ref image.table.entries.slots id).kind 1)
    (set!
      (array-ref image.table.entries.slots id).size
      (sym.constant actual-size))
    (Ok unit)))

(define (emit-data-bytes! [s : (&mut run Section)] [data : (& (Slice u8))]) : Status
  (when (= s.ty 8) (return (Err "data bytes in NOBITS section")))
  (let
    [n (length data)]
    (buf.byte-buf-builder-reserve (&mut s.raw) n)
    (let
      [base s.raw.len]
      (for [i (iterator.range 0 n)]
        (set! (array-ref s.raw.slots (+ base i)) (array-ref data i)))
      (set! s.raw.len (+ base n))))
  (Ok unit))

(define (emit-data-str!
  [s : (&mut run Section)]
  [text : (& str)]
  [nul-terminate : bool]) : Status
  (when (= s.ty 8) (return (Err "string in NOBITS section")))
  (let
    [n (string.string-length text)]
    [extra : i64
      (if nul-terminate
        1
        0)]
    (buf.byte-buf-builder-reserve (&mut s.raw) (+ n extra))
    (let
      [base s.raw.len]
      (for [i (iterator.range 0 n)]
        (set!
          (array-ref s.raw.slots (+ base i))
          (cast (string.string-ref text i) : u8)))
      (when
        nul-terminate
        (set! (array-ref s.raw.slots (+ base n)) (cast 0 : u8)))
      (set! s.raw.len (+ base (+ n extra)))))
  (Ok unit))

(define (emit-fill! [s : (&mut run Section)] [size : i64] [fill : i64]) : Status
  (when
    (or (< size 0) (and (= s.ty 8) (!= fill 0)))
    (return (Err "invalid section fill")))
  (end-run! s (Fill size (bit-and fill 255)) size)
  (Ok unit))

(define (emit-zero! [s : (&mut run Section)] [size : i64]) : Status
  (emit-fill! s size 0))

(define (emit-align! [s : (&mut run Section)] [alignment : i64]) : Status
  (alignment!
    s
    alignment
    (if (!= 0 (bit-and s.flags 4))
      -1
      0)
    0))

(define (select-elf-section!
  [image : (&mut img Image)]
  [name : (& str)]
  [ty : i64]
  [flags : i64]
  [entry-size : i64]
  [group : i64]
  [link-name : (& str)]) : Status
  (select-section! image name ty flags entry-size group link-name))

(define (select-coff-section!
  [image : (&mut img Image)]
  [name : (& str)]
  [ty : i64]
  [flags : i64]
  [comdat : i64]
  [group : i64]) : Status
  (unless
    (or
      (= comdat coff-comdat-none)
      (= comdat coff-comdat-one-only)
      (= comdat coff-comdat-discard)
      (= comdat coff-comdat-associative))
    (return (Err "unsupported COMDAT selection")))
  (when (and (> comdat 0) (< group 0)) (return (Err "missing COMDAT key")))
  (select-section! image name ty flags comdat group ""))