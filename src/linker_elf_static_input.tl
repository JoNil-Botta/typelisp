;; Translate checked ET_REL records and the selected ordinary GNU ar members
;; to the link graph. Only compiler-owned objects enter this profile.
(import linker_elf_object_reader as elf)
(import linker_ar_dialect_reader as ar)
(import linker_archive_core as archive)
(import linker_static_graph as graph)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.byte_le as le)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(define code : i64
  1)
(define rodata : i64
  2)
(define abort-rows : i64
  3)
(define data : i64
  4)
(define bss : i64
  5)
(define tbss : i64
  6)
(define first-row : i64
  -4)
(define past-rows : i64
  -5)

(define (span-name [bytes : (& b (__tl_dyn-array u8))] [span : (& elf.ElfSpan)]) : String
  (unsafe
    (string-from-bytes
      (ptr-offset (__tl_array-data (deref bytes)) span.offset)
      span.size)))

(define (storage [s : (& elf.ElfSection)] [name : (& str)]) : i64
  (let
    [flags : i64 (bit-and (cast s.flags : i64) (bit-not 512))]
    (cond
      [(= (bit-and flags 2) 0) 0]
      [(and (= flags 6) (= s.section-type 1)) code]
      [(and
          (or (= flags 2) (and (= flags 50) (= s.entry-size (cast 1 : u64))))
          (= s.section-type 1))
        rodata]
      [(and
          (= flags 130)
          (= s.section-type 1)
          (string.eq name "tl_abort_sites"))
        abort-rows]
      [(and (= flags 3) (= s.section-type 1)) data]
      [(and (= flags 3) (= s.section-type 8)) bss]
      [(and (= flags 1027) (= s.section-type 8)) tbss]
      [else -1])))

(define (symbol-index
  [obj : (& o (elf.ElfObject input))]
  [id : (& elf.ElfEntryId)]) : i64
  (+ (array-ref obj.sections id.section.index).symbol-start id.index))

(define (consume!
  [g : (&mut graph.Graph)]
  [signatures : (&mut names.Map)]
  [obj : (& o (elf.ElfObject input))]) : graph.Status
  (let
    [base : i64 g.sections.len]
    [first-symbol : i64 g.symbols.len]
    [count : i64 (array-length obj.sections)]
    [discard : (__tl_dyn-array bool) (__tl_make-array bool count)]
    (unless
      (and
        (= obj.header.flags 0)
        (= obj.header.entry (cast 0 : u64))
        (= obj.header.abi-version 0))
      (return (Err "unsupported ELF object ABI")))
    (for [i (iterator.range 0 (array-length obj.groups))]
      (let
        [group : (& o elf.ElfGroup) (& (array-ref obj.groups i))]
        [key : String
          (span-name
            obj.bytes
            (&
              (array-ref obj.symbols (symbol-index obj (& group.signature))).name))]
        (unless
          (= group.flags 1)
          (return (Err "unsupported ELF section group")))
        (unless
          (names.insert-if-absent-ref! signatures key 1)
          (for [j (iterator.range 0 group.member-count)]
            (set!
              (array-ref
                discard
                (array-ref obj.members (+ group.member-start j)).index)
              true)))))
    (for [i (iterator.range 0 count)]
      (let
        [s : (& o elf.ElfSection) (& (array-ref obj.sections i))]
        [name : String (span-name obj.bytes (& s.name))]
        [class : i64
          (if (array-ref discard i)
            0
            (storage s (& name)))]
        (when
          (or (< class 0) (and s.gnu-stack (elf.flag? s.flags 4)))
          (return (Err (cat.str-cat "unsupported ELF section: " name))))
        (when
          (and
            (> class 0)
            (or
              (= s.alignment (cast 0 : u64))
              (> s.alignment (cast 4096 : u64))
              (> s.size (cast 268435456 : u64))))
          (return (Err "ELF section exceeds layout limits")))
        (let
          [n : i64
            (if (and (> class 0) (!= s.section-type 8))
              s.payload.size
              0)]
          [contents : (__tl_dyn-array u8) (__tl_make-array u8 n)]
          (buf.byte-buf-builder-copy-array-range-into
            (&mut contents)
            0
            obj.bytes
            s.payload.offset
            n)
          (graph.add-section!
            g
            (graph.LinkSection
              name
              class
              (cast s.alignment : i64)
              (cast s.size : i64)
              contents
              -1
              -1
              -1
              false
              0)))))
    (for [i (iterator.range 0 count)]
      (when
        (= (array-ref g.sections.slots (+ base i)).class abort-rows)
        (let
          [owner : i64 (array-ref obj.sections i).link]
          (unless
            (and (> owner 0) (< owner count))
            (return (Err "invalid abort row owner")))
          (graph.associate! g (+ base owner) (+ base i)))))
    (for [i (iterator.range 0 (array-length obj.symbols))]
      (let
        [s : (& o elf.ElfSymbol) (& (array-ref obj.symbols i))]
        [name : String (span-name obj.bytes (& s.name))]
        [sec : i64
          (match s.section
            [(DefinedSection id)
              (if (array-ref discard id.index)
                graph.undefined
                (+ base id.index))]
            [(CommonSection) g.sections.len]
            [(Undefined)
              (if (= s.id.index 0)
                graph.absolute
                graph.undefined)]
            [(Absolute) graph.absolute]
            [_ -9])]
        [common : bool
          (match s.section
            [(CommonSection) true]
            [_ false])]
        [weak : bool
          (match s.binding
            [(Weak) true]
            [_ false])]
        [external : bool
          (match s.binding
            [(Local) false]
            [(Global) true]
            [(Weak) true]
            [_ false])]
        [tls : bool
          (match s.symbol-type
            [(TlsSymbol) true]
            [_ false])]
        (unless
          (match s.binding
            [(Local) true]
            [_ external])
          (return (Err "unsupported ELF symbol binding")))
        (when
          (or
            (= sec -9)
            (match s.symbol-type
              [(GnuIfunc) true]
              [(UnknownSymbolType _) true]
              [_ false]))
          (return (Err (cat.str-cat "unsupported ELF symbol: " name))))
        (when
          common
          (unless
            (and
              external
              (not weak)
              (not tls)
              (> s.value (cast 0 : u64))
              (elf.alignment? s.value)
              (<= s.value (cast 4096 : u64))
              (<= s.size (cast 268435456 : u64)))
            (return (Err "invalid common symbol storage")))
          (graph.add-section!
            g
            (graph.LinkSection
              (string.copy (& name))
              bss
              (cast s.value : i64)
              (cast s.size : i64)
              (__tl_make-array u8 0)
              -1
              -1
              -1
              false
              0)))
        (when
          (and external (= s.name.size 0))
          (return (Err "unnamed external ELF symbol")))
        (when
          (and (not common) (>= sec 0))
          (let
            [size : u64 (array-ref obj.sections (- sec base)).size]
            (when
              (or (> s.value size) (> s.size (- size s.value)))
              (return
                (Err (cat.str-cat "ELF symbol outside its section: " name))))))
        (try
          (graph.add-symbol!
            g
            (graph.LinkSymbol
              name
              sec
              (if common
                0
                (cast s.value : i64))
              external
              weak
              tls
              common
              (le.byte-le-at obj.bytes (+ s.id.offset 4))
              s.other
              (cast s.size : i64))))))
    (for [i (iterator.range 0 (array-length obj.relocations))]
      (let
        [r : (& o elf.ElfRelocation) (& (array-ref obj.relocations i))]
        [source : i64 (+ base r.target.index)]
        (when
          (> (array-ref g.sections.slots source).class 0)
          (graph.add-edge!
            g
            source
            (graph.LinkEdge
              (+ first-symbol (symbol-index obj (& r.symbol)))
              (cast r.offset : i64)
              r.number
              r.addend
              -1)))))
    (Ok)))

(define (add-object!
  [g : (&mut graph.Graph)]
  [signatures : (&mut names.Map)]
  [bytes : (& b (__tl_dyn-array u8))]) : graph.Status
  (let
    [request : elf.ElfReadRequest
      (elf.ElfReadRequest
        (elf.ElfIdentity (cast g.sections.len : u64) (cast 0 : u64))
        (elf.default-limits))]
    (match (elf.read-object bytes (& request))
      [(ReadObject obj) (consume! g signatures (& obj))]
      [(ReadFailed error)
        (Err
          (cat.str-cat
            "invalid ELF object at byte "
            (string.int->string error.offset)))])))

(define (extract!
  [g : (&mut graph.Graph)]
  [signatures : (&mut names.Map)]
  [bytes : (& input str)]) : graph.Status
  (match (ar.read
    bytes
    (archive.ArchiveIdentity (cast 1 : u64) (cast 0 : u64))
    (GnuSystemV)
    (archive.ArchiveLimits 67108864 16384 67108864 4 1048576 1 536870912))
    [(ReadFailed error)
      (Err
        (cat.str-cat
          "invalid runtime archive at byte "
          (string.int->string error.offset)))]
    [(ReadArchive lib)
      (let
        [loaded : (__tl_dyn-array bool)
          (__tl_make-array bool (array-length lib.members))]
        [changed : bool true]
        [work : i64 16777216]
        (when
          (< lib.index-member 0)
          (return (Err "runtime archive has no symbol index")))
        (while changed
          (when
            (< work (array-length lib.hints))
            (return (Err "runtime archive extraction work limit")))
          (-= work (array-length lib.hints))
          (set! changed false)
          (for [i (iterator.range 0 (array-length lib.hints))]
            (let
              [hint : (& lib ar.ArSymbolHint) (& (array-ref lib.hints i))]
              [ordinal : i64 hint.target.ordinal]
              (unless
                (array-ref loaded ordinal)
                (let
                  [name : (& input str)
                    (string.substring-view
                      bytes
                      hint.name-offset
                      hint.name-size)]
                  (when
                    (= (graph.global g name) graph.undefined)
                    (let
                      [m : (& lib ar.ArMember)
                        (& (array-ref lib.members ordinal))]
                      [contents : byte_buf.ByteBuf
                        (byte_buf.from-bytes-range
                          (byte_buf.str-as-bytes bytes)
                          m.content-offset
                          m.content-size)]
                      (try
                        (add-object!
                          g
                          signatures
                          (& (byte_buf.to-array contents))))
                      (when
                        (< (graph.global g name) 0)
                        (return
                          (Err
                            (cat.str-cat
                              "runtime archive index names missing definition: "
                              (string.copy name)))))
                      (when
                        (< (graph.global g name) 0)
                        (return
                          (Err "runtime archive index disagrees with member")))
                      (set! (array-ref loaded ordinal) true)
                      (set! changed true))))))))
        (Ok))]))