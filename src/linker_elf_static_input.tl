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
          (and (> class 0) (= s.alignment (cast 0 : u64)))
          (return (Err "invalid allocated section alignment")))
        (when
          (and
            (> class 0)
            (or
              (> s.alignment (cast 4096 : u64))
              (> s.size (cast 268435456 : u64))))
          (return (Err (graph.capacity! g "ELF section exceeds layout limits"))))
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
              -1
              false
              0)))))
    ;; A ring keeps every allocated peer live from any entry into a winning group.
    (for [i (iterator.range 0 (array-length obj.groups))]
      (let
        [group : (& o elf.ElfGroup) (& (array-ref obj.groups i))]
        [first : i64 -1]
        [last : i64 -1]
        (for [j (iterator.range 0 group.member-count)]
          (let
            [sec : i64
              (+ base (array-ref obj.members (+ group.member-start j)).index)]
            (when
              (> (array-ref g.sections.slots sec).class 0)
              (if (< last 0)
                (set! first sec)
                (set! (array-ref g.sections.slots last).group-peer sec))
              (set! last sec))))
        (when
          (>= last 0)
          (set! (array-ref g.sections.slots last).group-peer first))))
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
              (elf.alignment? s.value))
            (return (Err "invalid common symbol storage")))
          (when
            (or (> s.value (cast 4096 : u64)) (> s.size (cast 268435456 : u64)))
            (return
              (Err (graph.capacity! g "common symbol exceeds layout limits"))))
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

(define max-input : i64
  536870912)

(define (compiler-request [identity : i64]) : elf.ElfReadRequest
  (let
    [limits : elf.ElfLimits (elf.default-limits)]
    ;; Permit a full-size image payload plus non-loadable object metadata.
    (set! limits.max-input-bytes max-input)
    (elf.ElfReadRequest
      (elf.ElfIdentity (cast identity : u64) (cast 0 : u64))
      limits)))

(define (read-error
  [g : (&mut graph.Graph)]
  [error : (& elf.ElfError)]
  [path : (& str)]
  [member : i64]
  [base : i64]) : graph.Status
  (let
    [capacity
      (match error.kind
        [(or (InputLimit) (SectionLimit) (SymbolLimit) (RelocationLimit)
             (GroupLimit) (NoteLimit) (StringLimit) (RetainedLimit) (WorkLimit))
          true]
        [_ false])]
    [reason
      (if capacity
        "ELF object exceeds reader capacity"
        "invalid ELF object")]
    [message
      (if (< member 0)
        (cat.str-cat reason " at byte " (string.int->string error.offset))
        (ar.diagnostic path member -1 (+ base error.offset) reason))]
    (Err
      (if capacity
        (graph.capacity! g message)
        message))))

(define (add-object!
  [g : (&mut graph.Graph)]
  [signatures : (&mut names.Map)]
  [bytes : (& b (__tl_dyn-array u8))]) : graph.Status
  (match (elf.read-object bytes (& (compiler-request g.sections.len)))
    [(ReadObject obj) (consume! g signatures (& obj))]
    [(ReadFailed error) (read-error g (& error) "" -1 0)]))

;; Heap keys are (archive pass * hint count + index). Demands introduced
;; behind the cursor belong to the following pass, as in a sequential scan.
(defstruct Requests
  (heads names.Map)
  (next (__tl_dyn-array i64))
  (heap (__tl_dyn-array i64))
  (len i64))

(define (push! [q : (&mut Requests)] [key : i64]) : unit
  (let
    [i : i64 q.len]
    (+= q.len 1)
    (while (> i 0)
      (let
        [parent : i64 (/ (- i 1) 2)]
        (when (<= (array-ref q.heap parent) key) (break))
        (set! (array-ref q.heap i) (array-ref q.heap parent))
        (set! i parent)))
    (set! (array-ref q.heap i) key)))

(define (pop! [q : (&mut Requests)]) : i64
  (let
    [result : i64 (array-ref q.heap 0)]
    [key : i64 (array-ref q.heap (- q.len 1))]
    [i : i64 0]
    (-= q.len 1)
    (while (< (+ (* i 2) 1) q.len)
      (let
        [child : i64 (+ (* i 2) 1)]
        (when
          (and
            (< (+ child 1) q.len)
            (< (array-ref q.heap (+ child 1)) (array-ref q.heap child)))
          (+= child 1))
        (when (<= key (array-ref q.heap child)) (break))
        (set! (array-ref q.heap i) (array-ref q.heap child))
        (set! i child)))
    (set! (array-ref q.heap i) key)
    result))

(define (demand? [g : (& graph.Graph)] [winner : i64]) : bool
  (or
    (= winner graph.undefined)
    (and (>= winner 0) (array-ref g.symbols.slots winner).common)))

(define (schedule!
  [q : (&mut Requests)]
  [g : (& g graph.Graph)]
  [start : i64]
  [cursor : i64]) : unit
  (let
    [count : i64 (array-length q.next)]
    (for [j (iterator.range start g.symbols.len)]
      (let
        [s : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots j))]
        (when
          (and s.global (demand? g (graph.global g (& s.name))))
          (let
            [i : i64
              (names.lookup-value-or
                (names.get-borrowed (& q.heads) (& s.name))
                -1)]
            (when
              (>= i 0)
              (names.insert-ref! (&mut q.heads) (string.copy (& s.name)) -1)
              (while (>= i 0)
                (let
                  [pass : i64
                    (if (< cursor 0)
                      0
                      (/ cursor count))]
                  (when (and (>= cursor 0) (<= i (% cursor count))) (+= pass 1))
                  (push! q (+ (* pass count) i)))
                (set! i (array-ref q.next i))))))))))

(defstruct MemberState
  (loaded bool)
  (probed bool)
  (first-hint i64)
  (definitions names.Map))

;; Keep only indexed names. The cache is bounded by the ar index even if
;; many ELF symbols share offsets into the same string table.
(define (probe-definitions!
  [state : (&mut MemberState)]
  [previous : (& (Slice i64))]
  [lib : (& lib (ar.ArArchive input))]
  [bytes : (& input str)]
  [member-offset : i64]
  [obj : (& o (elf.ElfObject raw))]) : unit
  (set! state.definitions (names.new))
  (let
    [link : i64 state.first-hint]
    (while (> link 0)
      (let
        [i : i64 (- link 1)]
        [hint : (& lib ar.ArSymbolHint) (& (array-ref lib.hints i))]
        (names.insert-ref!
          (&mut state.definitions)
          (string.copy
            (string.substring-view bytes hint.name-offset hint.name-size))
          0)
        (set! link (array-ref previous i)))))
  (for [i (iterator.range 0 (array-length obj.symbols))]
    (let
      [s : (& o elf.ElfSymbol) (& (array-ref obj.symbols i))]
      (when
        (and
          (match s.binding
            [(Global) true]
            [_ false])
          (match s.symbol-type
            [(or (ObjectSymbol) (NoType) (TlsSymbol)) true]
            [_ false])
          (match s.section
            [(or (DefinedSection _) (Absolute)) true]
            [_ false]))
        (let
          [name : (& input str)
            (string.substring-view
              bytes
              (+ member-offset s.name.offset)
              s.name.size)]
          (when
            (=
              (names.lookup-value-or
                (names.get-borrowed (& state.definitions) name)
                -1)
              0)
            (names.insert-ref! (&mut state.definitions) (string.copy name) 1))))))
  (set! state.probed true))

(define (eligible? [state : (& MemberState)] [name : (& str)]) : bool
  (=
    (names.lookup-value-or (names.get-borrowed (& state.definitions) name) 0)
    1))

(define (extract!
  [g : (&mut graph.Graph)]
  [signatures : (&mut names.Map)]
  [path : (& str)]
  [bytes : (& input str)]) : graph.Status
  (match (ar.read
    bytes
    (archive.ArchiveIdentity (cast 1 : u64) (cast 0 : u64))
    (GnuSystemV)
    (archive.ArchiveLimits max-input 16384 67108864 4 1048576 1 536870912))
    [(ReadFailed error)
      (match error.kind
        [(Container
            (or
              (InputLimit)
              (MemberLimit)
              (RetainedLimit)
              (SpecialLimit)
              (IndexLimit)
              (WorkLimit)))
          (Err (graph.capacity! g (ar.error-message path (& error))))]
        [_ (Err (ar.error-message path (& error)))])]
    [(ReadArchive lib)
      (let
        [count : i64 (array-length lib.hints)]
        [states : (__tl_dyn-array MemberState)
          (__tl_make-array MemberState (array-length lib.members))]
        [previous : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        [q : Requests
          (Requests
            (names.with-capacity 32)
            (__tl_make-array i64 count)
            (__tl_make-array i64 count)
            0)]
        (when
          (< lib.index-member 0)
          (return
            (Err
              (ar.diagnostic path -1 -1 8 "runtime archive has no symbol index"))))
        (for [i (iterator.range 0 count)]
          (let
            [hint : (& lib ar.ArSymbolHint) (& (array-ref lib.hints i))]
            [name : (& input str)
              (string.substring-view bytes hint.name-offset hint.name-size)]
            (set!
              (array-ref previous i)
              (array-ref states hint.target.ordinal).first-hint)
            (set! (array-ref states hint.target.ordinal).first-hint (+ i 1))
            (set!
              (array-ref q.next i)
              (names.lookup-value-or (names.get-borrowed (& q.heads) name) -1))
            (names.insert-ref! (&mut q.heads) (string.copy name) i)))
        (schedule! (&mut q) g 0 -1)
        (while (> q.len 0)
          (let
            [key : i64 (pop! (&mut q))]
            [hint : (& lib ar.ArSymbolHint)
              (& (array-ref lib.hints (% key count)))]
            [state : (&mut states MemberState)
              (&mut (array-ref states hint.target.ordinal))]
            [name : (& input str)
              (string.substring-view bytes hint.name-offset hint.name-size)]
            [prior : i64 (graph.global g name)]
            (when
              (and
                (not state.loaded)
                (demand? g prior)
                (or
                  (= prior graph.undefined)
                  (not state.probed)
                  (eligible? state name)))
              (let
                [m : (& lib ar.ArMember)
                  (& (array-ref lib.members hint.target.ordinal))]
                [raw : (__tl_dyn-array u8)
                  (byte_buf.to-array
                    (byte_buf.from-bytes-range
                      (byte_buf.str-as-bytes bytes)
                      m.content-offset
                      m.content-size))]
                (match (elf.read-object
                  (& raw)
                  (& (compiler-request g.sections.len)))
                  [(ReadFailed error)
                    (return
                      (read-error
                        g
                        (& error)
                        path
                        hint.target.ordinal
                        m.content-offset))]
                  [(ReadObject obj)
                    (when
                      (and (!= prior graph.undefined) (not state.probed))
                      (probe-definitions!
                        state
                        (slice-view previous 0 count)
                        (& lib)
                        bytes
                        m.content-offset
                        (& obj)))
                    (when
                      (or (= prior graph.undefined) (eligible? state name))
                      (let
                        [start : i64 g.symbols.len]
                        (match (consume! g signatures (& obj))
                          [(Ok) unit]
                          [(Err reason)
                            (return
                              (Err
                                (ar.diagnostic
                                  path
                                  hint.target.ordinal
                                  -1
                                  m.content-offset
                                  reason)))])
                        (when
                          (< (graph.global g name) 0)
                          (return
                            (Err
                              (ar.diagnostic
                                path
                                lib.index-member
                                (% key count)
                                hint.name-offset
                                (cat.str-cat
                                  "runtime archive index names missing definition: "
                                  (string.copy name))))))
                        (set! state.loaded true)
                        (schedule! (&mut q) g start key)))])))))
        (Ok))]))