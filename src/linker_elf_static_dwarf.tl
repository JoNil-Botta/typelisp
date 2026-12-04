;; TypeLisp emits one DWARF32 CU. Decode the emitted records and consume each
;; physical RELA exactly once. Compact complete owner records after selection.
(import compiler_object_layout as object_layout)
(import linker_dwarf_scan_core as scan)
(import linker_elf_static_dwarf_profile as profile)
(import linker_static_graph as graph)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le as le)
(import stdlib.leb128)
(import stdlib.iterator)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as extents)
(import stdlib.vector)

(defstruct MemberBound
  (type-offset i64)
  (available i64))

(import (vector.vector MemberBound core) as bounds)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(defstruct Section
  (bytes (__tl_dyn-array u8))
  (edges (__tl_dyn-array i64))
  (used i64)
  (at i64)
  (owner i64)
  (addend i64)
  (out buf.ByteBufBuilder))

(define (load-section [g : (&mut g graph.Graph)] [id : i64]) : Section
  (when
    (< id 0)
    (return
      (Section
        (__tl_make-array u8 0)
        (__tl_make-array i64 0)
        0
        0
        -1
        0
        (buf.byte-buf-builder-new))))
  (let
    [s : (&mut g graph.LinkSection) (&mut (array-ref g.sections.slots id))]
    [count : i64 0]
    [e : i64 s.first-edge]
    (while (>= e 0)
      (+= count 1)
      (set! e (array-ref g.edges.slots e).next))
    (let
      [edges : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      ;; The inventory scan has finished. Compaction takes ownership of the
      ;; admitted payload; allocated image sections keep their original bytes.
      [bytes (replace! s.bytes (__tl_make-array u8 0))]
      (set! e s.first-edge)
      (while (>= e 0)
        (set! count (- count 1))
        (set! (array-ref edges count) e)
        (set! e (array-ref g.edges.slots e).next))
      ;; The compiler writes ascending RELAs. ELF does not require that order.
      (let
        [sorted true]
        (for [i (iterator.range 1 (array-length edges))]
          (when
            (<
              (array-ref g.edges.slots (array-ref edges i)).offset
              (array-ref g.edges.slots (array-ref edges (- i 1))).offset)
            (set! sorted false)))
        (unless
          sorted
          (let
            [n (array-length edges)]
            [offsets : (__tl_dyn-array i64) (__tl_make-array i64 n)]
            [ordered : (__tl_dyn-array i64) (__tl_make-array i64 n)]
            (for [i (iterator.range 0 n)]
              (set!
                (array-ref offsets i)
                (array-ref g.edges.slots (array-ref edges i)).offset))
            (let
              [order (scan.linker-dwarf-order (& offsets) (& edges) n)]
              (for [i (iterator.range 0 n)]
                (set!
                  (array-ref ordered i)
                  (array-ref edges (array-ref order i)))))
            (set! edges ordered))))
      (Section bytes edges 0 0 -1 0 (buf.byte-buf-builder-with-capacity s.size)))))

(define (take! [s : (&mut Section)]) : i64
  (if (< s.at (array-length s.bytes))
    (let
      [v (le.byte-le-at (& s.bytes) s.at)]
      (+= s.at 1)
      v)
    -1))

(define (cstring! [s : (&mut Section)]) : bool
  (while (< s.at (array-length s.bytes))
    (when (= (take! s) 0) (return true)))
  false)

(define (number! [s : (&mut Section)] [signed? : bool]) : leb128.Decoded
  (let
    [v
      (if signed?
        (leb128.decode-signed (& s.bytes) s.at (array-length s.bytes))
        (leb128.decode-unsigned (& s.bytes) s.at (array-length s.bytes)))]
    (set! s.at v.next)
    v))

(define (keep! [s : (&mut Section)] [start : i64]) : unit
  (buf.byte-buf-builder-append-array-range
    (&mut s.out)
    (& s.bytes)
    start
    (- s.at start)))

(define (unit-length? [s : (& Section)]) : bool
  (and
    (>= (array-length s.bytes) 4)
    (= (le.read-u32 (& s.bytes) 0) (- (array-length s.bytes) 4))))

(define (finish-unit! [s : (&mut Section)]) : unit
  (le.set-u32! (&mut s.out.slots) 0 (- s.out.len 4)))

;; The emitter uses only section-symbol RELA, with zero stored operands. For
;; code the addend may denote the past-end byte. Each caller checks its span.
(define (field! [g : (& g graph.Graph)] [s : (&mut Section)] [class : i64]) : graph.Status
  (let
    [code? (= class input.code)]
    [width : i64
      (if code?
        8
        4)]
    (unless
      (and
        (<= (+ s.at width) (array-length s.bytes))
        (< s.used (array-length s.edges)))
      (return (Err "missing DWARF RELA field")))
    (let
      [e : (& g graph.LinkEdge)
        (& (array-ref g.edges.slots (array-ref s.edges s.used)))]
      [id (array-ref g.symbols.slots e.symbol).section]
      [owner : (& g graph.LinkSection) (& (array-ref g.sections.slots id))]
      (unless
        (and
          (= e.offset s.at)
          (=
            e.kind
            (if code?
              1
              10))
          (or
            (= owner.class class)
            (and code? (= owner.class input.discarded-code)))
          (>= e.addend 0)
          (<= e.addend owner.size)
          (=
            (if code?
              (le.read-u64 (& s.bytes) s.at)
              (le.read-u32 (& s.bytes) s.at))
            0))
        (return (Err "invalid DWARF relocation offset, width or target")))
      (set! s.owner id)
      (set! s.addend e.addend)
      (if code?
        (le.set-u64!
          (&mut s.bytes)
          s.at
          (+ layout.image-base (+ owner.offset e.addend)))
        (le.set-u32! (&mut s.bytes) s.at e.addend))
      (+= s.used 1)
      (+= s.at width)
      (Ok))))

(define (line-header! [s : (&mut Section)] [v5 : bool]) : i64
  (let
    [n (array-length s.bytes)]
    [files : i64 0]
    [fixed : (Array u8 16) (array 1 251 14 13 0 1 1 1 1 0 0 0 1 0 0 1)]
    (unless
      (and
        (unit-length? s)
        (>= n 30)
        (=
          (le.read-u16 (& s.bytes) 4)
          (if v5
            5
            3)))
      (return -1))
    (set! s.at 6)
    (when v5 (unless (and (= (take! s) 8) (= (take! s) 0)) (return -1)))
    (let
      [end (+ (+ s.at 4) (le.read-u32 (& s.bytes) s.at))]
      (+= s.at 4)
      (unless
        (and (<= end n) (= (take! s) 1) (or (not v5) (= (take! s) 1)))
        (return -1))
      (for [i (iterator.range 0 16)]
        (unless (= (take! s) (cast (array-ref fixed i) : i64)) (return -1)))
      (if v5
        (for [table (iterator.range 0 2)]
          (unless
            (and (= (take! s) 1) (= (take! s) 1) (= (take! s) 8))
            (return -1))
          (let
            [count (number! s false)]
            (unless
              (and
                count.ok?
                (> count.value 0)
                (<= count.value (- end s.at))
                (or (= table 1) (= count.value 1)))
              (return -1))
            (for [i (iterator.range 0 count.value)]
              (unless (cstring! s) (return -1)))
            (when (= table 1) (set! files count.value))))
        (begin
          (unless (= (take! s) 0) (return -1))
          (while (and (< s.at end) (!= (le.byte-le-at (& s.bytes) s.at) 0))
            (unless
              (and (cstring! s) (= (take! s) 0) (= (take! s) 0) (= (take! s) 0))
              (return -1))
            (+= files 1))
          (unless (= (take! s) 0) (return -1))))
      (if (= s.at end)
        files
        -1))))

(define (lines!
  [g : (& g graph.Graph)]
  [s : (&mut Section)]
  [v5 : bool]
  [files : i64]
  [owners : (&mut (__tl_dyn-array u8))]) : graph.Status
  (keep! s 0)
  (while (< s.at (array-length s.bytes))
    (let
      [start s.at]
      (unless
        (and (= (take! s) 0) (= (take! s) 9) (= (take! s) 2))
        (return (Err "expected DW_LNE_set_address")))
      (try (field! g s input.code))
      (let
        [owner : (& g graph.LinkSection)
          (& (array-ref g.sections.slots s.owner))]
        [pc s.addend]
        [file : i64 1]
        [line : i64 1]
        [row? false]
        [first-file : i64
          (if v5
            0
            1)]
        [done false]
        (unless
          (= (array-ref owners s.owner) (cast 0 : u8))
          (return (Err "duplicate DWARF line owner")))
        (set! (array-ref owners s.owner) (cast 1 : u8))
        (while (not done)
          (let
            [op (take! s)]
            (cond
              [(= op 0)
                (unless
                  (and (= (take! s) 1) (= (take! s) 1) row? (= pc owner.size))
                  (return (Err "invalid DWARF line sequence endpoint")))
                (set! done true)]
              [(= op 1)
                (unless
                  (and (>= file first-file) (< file (+ files first-file)))
                  (return (Err "invalid DWARF line file index")))
                (set! row? true)]
              [(= op 10) unit]
              [(and (>= op 2) (<= op 5))
                (let
                  [v (number! s (= op 3))]
                  (unless
                    (and v.ok? (or (= op 3) (>= v.value 0)))
                    (return (Err "invalid DWARF line operand")))
                  (when (= op 4) (set! file v.value))
                  (when
                    (= op 3)
                    (+= line v.value)
                    (when (< line 0) (return (Err "invalid DWARF line number"))))
                  (when
                    (= op 2)
                    (when
                      (> v.value (- owner.size pc))
                      (return (Err "DWARF line leaves code section")))
                    (+= pc v.value)))]
              [else (return (Err "unsupported DWARF line opcode"))])))
        (when owner.live (keep! s start)))))
  (finish-unit! s)
  (Ok))

(define (list-header! [s : (&mut Section)]) : graph.Status
  (unless
    (and
      (>= (array-length s.bytes) 12)
      (unit-length? s)
      (= (le.read-u16 (& s.bytes) 4) 5)
      (= (le.byte-le-at (& s.bytes) 6) 8)
      (= (le.byte-le-at (& s.bytes) 7) 0)
      (= (le.read-u32 (& s.bytes) 8) 0))
    (return (Err "unsupported DWARF5 list header")))
  (set! s.at 12)
  (keep! s 0)
  (Ok))

(define (ranges!
  [g : (& g graph.Graph)]
  [s : (&mut Section)]
  [v5 : bool]
  [owners : (&mut (__tl_dyn-array u8))]) : graph.Status
  (let
    [n (array-length s.bytes)]
    [term : i64
      (if v5
        1
        16)]
    (when v5 (try (list-header! s)))
    (while (< s.at (- n term))
      (let
        [start s.at]
        (when
          (and v5 (!= (take! s) 7))
          (return (Err "unsupported DW_RLE opcode")))
        (try (field! g s input.code))
        (let
          [owner s.owner]
          [size (array-ref g.sections.slots owner).size]
          (unless
            (and (= s.addend 0) (= (array-ref owners owner) (cast 1 : u8)))
            (return (Err "DWARF range does not match line owner")))
          (set! (array-ref owners owner) (cast 2 : u8))
          (if v5
            (let
              [v (number! s false)]
              (unless
                (and v.ok? (= v.value size))
                (return (Err "invalid DWARF range length"))))
            (begin
              (try (field! g s input.code))
              (unless
                (and (= s.owner owner) (= s.addend size))
                (return (Err "invalid DWARF range endpoint")))))
          (when (array-ref g.sections.slots owner).live (keep! s start)))))
    (unless (= s.at (- n term)) (return (Err "missing DWARF range terminator")))
    (while (< s.at n)
      (unless (= (take! s) 0) (return (Err "invalid DWARF range terminator"))))
    (for [i (iterator.range 0 (array-length owners))]
      (when
        (= (array-ref owners i) (cast 1 : u8))
        (return (Err "missing CU range for line sequence"))))
    (Ok)))

(define (complete-ranges!
  [g : (& g graph.Graph)]
  [s : (&mut Section)]
  [owners : (& (__tl_dyn-array u8))]
  [v5 : bool]) : graph.Status
  ;; The optimized emitter describes runtime functions without emitting line
  ;; sequences for them. After layout their CU must cover those sections too.
  (for [i (iterator.range 0 g.sections.len)]
    (when
      (= (array-ref owners i) (cast 3 : u8))
      (let
        [sec : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
        [address (+ layout.image-base sec.offset)]
        (when
          (> (+ s.out.len 32) layout.max-image)
          (return (Err "DWARF ranges exceed image limit")))
        (if v5
          (begin
            (buf.byte-buf-builder-push (&mut s.out) (cast 7 : u8))
            (le.push-u64! (&mut s.out) address)
            (leb128.push-unsigned! (&mut s.out) sec.size))
          (begin
            (le.push-u64! (&mut s.out) address)
            (le.push-u64! (&mut s.out) (+ address sec.size)))))))
  (if v5
    (begin
      (buf.byte-buf-builder-push (&mut s.out) (cast 0 : u8))
      (finish-unit! s))
    (begin
      (le.push-u64! (&mut s.out) 0)
      (le.push-u64! (&mut s.out) 0)))
  (Ok))

(define (frame-operand! [s : (&mut Section)]) : bool
  (and (= (take! s) 0x91) (number! s true).ok?))

;; A parameter lives at a CFA-relative address, behind the pointer at that
;; address, or in two distinct eight-byte spills. Preserve the expression
;; verbatim: only the enclosing range carries an address relocation.
(define (home-expression! [s : (&mut Section)] [size : i64]) : bool
  (unless
    (and (> size 0) (<= size (- (array-length s.bytes) s.at)))
    (return false))
  (let
    [end (+ s.at size)]
    (unless (frame-operand! s) (return false))
    (when
      (< s.at end)
      (let
        [op (take! s)]
        (unless
          (or
            (= op 6)
            (and
              (= op 0x93)
              (= (take! s) 8)
              (frame-operand! s)
              (= (take! s) 0x93)
              (= (take! s) 8)))
          (return false))))
    (= s.at end)))

;; The compiler gives each located parameter its own list, in DIE order.
;; Check it against the enclosing subprogram before discarding dead owners.
(define (location!
  [g : (& g graph.Graph)]
  [s : (&mut Section)]
  [owner : i64]
  [low : i64]
  [high : i64]) : graph.Status
  (let
    [start s.at]
    [last low]
    [entries : i64 0]
    (let
      [op (take! s)]
      (while (= op 8)
        (try (field! g s input.code))
        (let
          [length (number! s false)]
          [expr (number! s false)]
          (unless
            (and
              (= s.owner owner)
              (>= s.addend last)
              length.ok?
              (> length.value 0)
              (<= length.value (- high s.addend))
              expr.ok?
              (home-expression! s expr.value))
            (return (Err "invalid DWARF location range or expression")))
          (set! last (+ s.addend length.value))
          (+= entries 1))
        (set! op (take! s)))
      (unless
        (and (> entries 0) (= op 0))
        (return (Err "invalid DWARF location list terminator"))))
    (when (array-ref g.sections.slots owner).live (keep! s start))
    (Ok)))

(define (offset!
  [g : (& g graph.Graph)]
  [s : (&mut Section)]
  [slot : i64]
  [expected : i64]) : graph.Status
  (try (field! g s (+ profile.first slot)))
  (if (= s.addend expected)
    (Ok)
    (Err "DWARF section offset does not identify its record")))

(define (type-code? [code : i64]) : bool
  (or (= code 6) (= code 8) (= code 10) (= code 11)))

;; scan-cu already checked that every CU-relative ref4 names a DIE boundary.
;; Only these type DIEs are legal targets. They precede all compacted
;; subprograms, so forward, recursive and shared references keep their offsets.
(define (type-reference! [s : (&mut Section)]) : i64
  (unless (<= (+ s.at 4) (array-length s.bytes)) (return -1))
  (let
    [ref (le.read-u32 (& s.bytes) s.at)]
    (+= s.at 4)
    (if (and
      (< ref (array-length s.bytes))
      (type-code? (le.byte-le-at (& s.bytes) ref)))
      ref
      -1)))

(define (types! [s : (&mut Section)]) : graph.Status
  (let
    [sizes (extents.with-capacity 16)]
    [members (bounds.new)]
    (while (and
      (< s.at (array-length s.bytes))
      (type-code? (le.byte-le-at (& s.bytes) s.at)))
      (let
        [start s.at]
        [code (take! s)]
        (cond
          [(= code 10)
            (unless
              (and (= (take! s) 8) (>= (type-reference! s) 0))
              (return (Err "invalid DWARF pointer type")))
            (extents.insert-ref! (&mut sizes) start 8)]
          [else
            (unless (cstring! s) (return (Err "invalid DWARF type name")))
            (cond
              [(= code 6)
                (let
                  [size (take! s)]
                  (unless
                    (and (>= size 0) (>= (take! s) 0))
                    (return (Err "invalid DWARF base type")))
                  (extents.insert-ref! (&mut sizes) start size))]
              [(= code 8)
                (let
                  [size (number! s false)]
                  (unless
                    (and size.ok? (>= size.value 0))
                    (return (Err "invalid DWARF struct size")))
                  (extents.insert-ref! (&mut sizes) start size.value)
                  (let
                    [child (take! s)]
                    (while (= child 9)
                      (unless
                        (cstring! s)
                        (return (Err "invalid DWARF member")))
                      (let
                        [ref (type-reference! s)]
                        [offset (number! s false)]
                        (unless
                          (and
                            (>= ref 0)
                            offset.ok?
                            (>= offset.value 0)
                            (<= offset.value size.value))
                          (return (Err "invalid DWARF member")))
                        (bounds.push-ref!
                          (&mut members)
                          (MemberBound ref (- size.value offset.value))))
                      (set! child (take! s)))
                    (unless
                      (= child 0)
                      (return (Err "invalid DWARF struct child")))))]
              [else unit])])))
    ;; Type DIEs can point forward. Unspecified types carry no byte size.
    (for [i (iterator.range 0 members.len)]
      (let
        [member (& (array-ref members.slots i))]
        (match (extents.get (& sizes) member.type-offset)
          [(extents.LookupFound size)
            (when
              (> size member.available)
              (return (Err "invalid DWARF member extent")))]
          [(extents.LookupMissing) unit])))
    (Ok)))

(define (info!
  [g : (& g graph.Graph)]
  [s : (&mut Section)]
  [locs : (&mut Section)]
  [v5 : bool]
  [files : i64]
  [owners : (&mut (__tl_dyn-array u8))]) : graph.Status
  (let
    [end (array-length s.bytes)]
    (set!
      s.at
      (if v5
        8
        6))
    (try (offset! g s profile.abbrev 0))
    (unless
      (and (or v5 (= (take! s) 8)) (= (take! s) 1))
      (return (Err "expected compile unit DIE")))
    (when
      v5
      (unless (cstring! s) (return (Err "missing producer")))
      (+= s.at 2)
      (unless (and (cstring! s) (cstring! s)) (return (Err "missing CU path"))))
    (try (offset! g s profile.line 0))
    (try
      (offset!
        g
        s
        (if v5
          profile.rnglists
          profile.ranges)
        (if v5
          12
          0)))
    (unless
      v5
      (unless (and (cstring! s) (cstring! s)) (return (Err "missing CU name")))
      (+= s.at 2))
    (when v5 (try (list-header! locs)) (try (types! s)))
    (keep! s 0)
    (while (< s.at (- end 1))
      (let
        [start s.at]
        [abbrev (take! s)]
        (unless
          (and (or (= abbrev 2) (and v5 (= abbrev 7))) (cstring! s))
          (return (Err "expected DWARF subprogram")))
        (if v5
          (let
            [file (number! s false)]
            (unless
              (and file.ok? (>= file.value 0) (< file.value files))
              (return (Err "invalid subprogram file"))))
          (let
            [external (take! s)]
            (unless
              (or (= external 0) (= external 1))
              (return (Err "invalid external flag")))))
        (try (field! g s input.code))
        (let
          [owner s.owner]
          [low s.addend]
          [length (le.read-u64 (& s.bytes) s.at)]
          (unless
            (and
              (>= length 0)
              (<= length (- (array-ref g.sections.slots owner).size low)))
            (return (Err "subprogram outside code section")))
          (+= s.at 8)
          (when
            v5
            (unless
              (and (= (take! s) 1) (= (take! s) 0x9c))
              (return (Err "unsupported subprogram frame base")))
            (when
              (= abbrev 2)
              (let
                [param (take! s)]
                (while (!= param 0)
                  (unless
                    (and (>= param 3) (<= param 5) (cstring! s))
                    (return (Err "invalid formal parameter")))
                  (when
                    (= param 3)
                    (unless
                      (>= (type-reference! s) 0)
                      (return (Err "parameter type must reference a type DIE")))
                    (try (offset! g s profile.loclists locs.at))
                    (le.set-u32! (&mut s.bytes) (- s.at 4) locs.out.len)
                    (try (location! g locs owner low (+ low length))))
                  (set! param (take! s))))))
          (when
            (array-ref g.sections.slots owner).live
            (when
              (and (> length 0) (= (array-ref owners owner) (cast 0 : u8)))
              (set! (array-ref owners owner) (cast 3 : u8)))
            (keep! s start)))))
    (let
      [start s.at]
      (unless
        (and (= (take! s) 0) (= s.at end))
        (return (Err "invalid compile unit terminator")))
      (keep! s start))
    (finish-unit! s)
    (when
      v5
      (unless
        (= locs.at (array-length locs.bytes))
        (return (Err "unreferenced location list")))
      (finish-unit! locs))
    (Ok)))

(define (abbreviation?
  [bytes : (& (__tl_dyn-array u8))]
  [at : (&mut i64)]
  [code : i64]
  [tag : i64]
  [children : i64]
  [attributes : (& (Slice u8))]) : bool
  (let
    [p (deref at)]
    [n (length attributes)]
    [end (+ p (+ 5 n))]
    (unless
      (and
        (<= end (array-length bytes))
        (= (le.byte-le-at bytes p) code)
        (= (le.byte-le-at bytes (+ p 1)) tag)
        (= (le.byte-le-at bytes (+ p 2)) children)
        (= (le.read-u16 bytes (- end 2)) 0))
      (return false))
    (for [i (iterator.range 0 n)]
      (unless
        (= (array-ref bytes (+ (+ p 3) i)) (array-ref attributes i))
        (return false)))
    (set! (deref at) end)
    true))

;; Fixed attribute/form pairs in compiler_linux_asm_debug. The scanner validates
;; the DIE tree and its references. These schemas identify exactly which tree
;; and field layouts this linker can compact without retaining stale bytes.
(define (compiler-schema? [bytes : (& (__tl_dyn-array u8))] [v5 : bool]) : bool
  (let
    [at : i64 0]
    (if v5
      (let
        [cu : (Array u8 12)
          (array 0x25 8 0x13 5 3 8 0x1b 8 0x10 0x17 0x55 0x17)]
        [sub : (Array u8 10) (array 3 8 0x3a 0xf 0x11 1 0x12 7 0x40 0x18)]
        [param : (Array u8 6) (array 3 8 0x49 0x13 2 0x17)]
        [unavailable : (Array u8 2) (array 3 8)]
        [artificial : (Array u8 4) (array 3 8 0x34 0x19)]
        [base-type : (Array u8 6) (array 3 8 0xb 0xb 0x3e 0xb)]
        (unless
          (and
            (abbreviation? bytes (&mut at) 1 0x11 1 (& cu))
            (abbreviation? bytes (&mut at) 2 0x2e 1 (& sub))
            (abbreviation? bytes (&mut at) 7 0x2e 0 (& sub))
            (abbreviation? bytes (&mut at) 3 5 0 (& param))
            (abbreviation? bytes (&mut at) 4 5 0 (& unavailable))
            (abbreviation? bytes (&mut at) 5 5 0 (& artificial))
            (abbreviation? bytes (&mut at) 6 0x24 0 (& base-type)))
          (return false))
        (when
          (< (+ at 1) (array-length bytes))
          (let
            [structure : (Array u8 4) (array 3 8 0xb 0xf)]
            [member : (Array u8 6) (array 3 8 0x49 0x13 0x38 0xf)]
            [pointer : (Array u8 4) (array 0xb 0xb 0x49 0x13)]
            (unless
              (and
                (abbreviation? bytes (&mut at) 8 0x13 1 (& structure))
                (abbreviation? bytes (&mut at) 9 0xd 0 (& member))
                (abbreviation? bytes (&mut at) 10 0xf 0 (& pointer))
                (abbreviation? bytes (&mut at) 11 0x3b 0 (& unavailable)))
              (return false)))))
      (let
        [cu : (Array u8 10) (array 0x10 0x17 0x55 0x17 3 8 0x25 8 0x13 5)]
        [sub : (Array u8 8) (array 3 8 0x3f 0xc 0x11 1 0x12 7)]
        (unless
          (and
            (abbreviation? bytes (&mut at) 1 0x11 1 (& cu))
            (abbreviation? bytes (&mut at) 2 0x2e 0 (& sub)))
          (return false))))
    (and (= (+ at 1) (array-length bytes)) (= (le.byte-le-at bytes at) 0))))

(defstruct ScanStatus
  (code i64)
  (section i64)
  (offset i64))

;; The inventory and its retained DIE/reference indices are temporary. Keep
;; only physical IDs and the diagnostic position after releasing the arena.
(define (scan-cu
  [g : (& g graph.Graph)]
  [ids : (& (Array i64 6))]
  [count : i64]) : ScanStatus
  (let
    [views : (__tl_dyn-array scan.LinkerDwarfView)
      (__tl_make-array scan.LinkerDwarfView count)]
    [pos : i64 0]
    [limits (scan.linker-dwarf-default-limits)]
    (for [i (iterator.range 0 profile.count)]
      (let
        [id (array-ref ids i)]
        (when
          (>= id 0)
          (let
            [s : (& g graph.LinkSection) (& (array-ref g.sections.slots id))]
            [raw : (__tl_dyn-array u8) (__tl_make-array u8 s.size)]
            (object_layout.compiler-object-layout-copy-bytes!
              (&mut raw)
              0
              (& s.bytes)
              0
              s.size)
            (set!
              (array-ref views pos)
              (scan.LinkerDwarfView
                s.offset
                (- id s.offset)
                (scan.linker-dwarf-section-kind-from-name (& s.name))
                true
                raw))
            (+= pos 1)))))
    (set! limits.max-units 1)
    (set! limits.max-views 5)
    (set! limits.max-bytes layout.max-image)
    ;; Bound the temporary DIE index and reference inventory to the same
    ;; million-entry scale as the ELF reader's symbol and relocation limits.
    (set! limits.max-dies 1048576)
    (set! limits.max-references 1048576)
    (match (scan.linker-dwarf-scan views limits)
      [(Err e) (ScanStatus e.code e.section e.offset)]
      [(Ok inventory)
        (unless
          (= (array-length inventory.units) 1)
          (return (ScanStatus -1 -1 0)))
        (let
          [u : (& inventory scan.LinkerDwarfUnit)
            (& (array-ref inventory.units 0))]
          (if (and
            (=
              u.version
              (if (= count 5)
                5
                4))
            (= u.unit-type 1)
            (= u.address-size 8)
            (= u.abbrev-offset 0)
            (= u.root-tag 17))
            (ScanStatus 0 u.section 0)
            (ScanStatus -1 u.section u.offset)))])))

(define (store!
  [p : (&mut layout.Plan)]
  [index : i64]
  [slot : i64]
  [s : (& Section)]) : graph.Status
  (unless
    (= s.used (array-length s.edges))
    (return (Err "unexpected DWARF relocation")))
  (set!
    (array-ref p.debug index)
    (layout.DebugSection slot (buf.byte-buf-builder-finish-array (& s.out))))
  (Ok))

(define (prepare! [g : (&mut g graph.Graph)] [p : (&mut layout.Plan)]) : graph.Status
  (let
    [ids : (Array i64 6) (array -1 -1 -1 -1 -1 -1)]
    [count : i64 0]
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          (>= s.class profile.first)
          (let
            [slot (- s.class profile.first)]
            (set! (array-ref ids slot) i)
            (+= count 1)))))
    (when (= count 0) (return (Ok)))
    (let
      [v5 (= count 5)]
      [range-slot
        (if v5
          profile.rnglists
          profile.ranges)]
      [owners : (__tl_dyn-array u8) (__tl_make-array u8 g.sections.len)]
      (let
        [abbrev-id (array-ref ids profile.abbrev)]
        (unless
          (compiler-schema? (& (array-ref g.sections.slots abbrev-id).bytes) v5)
          (return (Err "unsupported TypeLisp abbreviation schema"))))
      (let
        [result (ScanStatus 0 0 0)]
        (with-arena
          dwarf-inventory
          (let
            [checked (scan-cu g (& ids) count)]
            (set! result.code checked.code)
            (set! result.section checked.section)
            (set! result.offset checked.offset)))
        (when
          (or
            (= result.code scan.linker-dwarf-error-reference-limit)
            (= result.code scan.linker-dwarf-error-die-limit)
            (= result.code scan.linker-dwarf-error-work-limit))
          (return (Err (graph.capacity! g "DWARF exceeds scanner capacity"))))
        (unless
          (= result.code 0)
          (return
            (Err
              (cat.str-cat
                "invalid DWARF CU, section "
                (string.int->string result.section)
                " byte "
                (string.int->string result.offset)
                " (scanner "
                (string.int->string result.code)
                ")")))))
      (let
        [abbrev (load-section g (array-ref ids profile.abbrev))]
        [line (load-section g (array-ref ids profile.line))]
        [info (load-section g (array-ref ids profile.info))]
        [ranges (load-section g (array-ref ids range-slot))]
        [locs (load-section g (array-ref ids profile.loclists))]
        [files (line-header! (&mut line) v5)]
        (unless (> files 0) (return (Err "unsupported DWARF line header")))
        (try (lines! g (&mut line) v5 files (&mut owners)))
        (try (ranges! g (&mut ranges) v5 (&mut owners)))
        (try (info! g (&mut info) (&mut locs) v5 files (&mut owners)))
        (try (complete-ranges! g (&mut ranges) (& owners) v5))
        (set! abbrev.at (array-length abbrev.bytes))
        (keep! (&mut abbrev) 0)
        (set! p.debug (__tl_make-array layout.DebugSection count))
        (try (store! p 0 profile.abbrev (& abbrev)))
        (try (store! p 1 profile.line (& line)))
        (try (store! p 2 profile.info (& info)))
        (try (store! p 3 range-slot (& ranges)))
        (when v5 (try (store! p 4 profile.loclists (& locs))))
        (Ok)))))