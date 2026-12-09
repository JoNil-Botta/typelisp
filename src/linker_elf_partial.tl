;; Relocatable ET_REL output (`ld -r`) over checked x86-64 ELF objects. Nothing
;; that a later final link could decide differently is decided here:
;; - every relocation stays a relocation, rebased to its merged section;
;; - every COMDAT group is kept as its own group, with its members and
;;   signature remapped. Groups are not deduplicated: the final link picks the
;;   winner, as it would among the original objects;
;; - globals merge by name (strong definition, then common, then weak
;;   definition, then undefined), and common symbols stay common.
;; Sections merge by name, type, flags and entry size. Group members,
;; SHF_LINK_ORDER and SFrame sections stay separate. `.note.GNU-stack` survives
;; only when every input has one, executable if any is; `.note.gnu.property`
;; survives only when byte-identical in every input. No runtime metadata
;; (`.eh_frame_hdr`, program headers) is created: it belongs to the final link.
(import linker_elf_object_reader as elf)
(import linker_elf_static_input as input)
(import linker_static_graph as graph)
(import linker_elf_static as static)
(import compiler_object_elf as encode)
(import compiler_object_layout as obj)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le as le)
(import stdlib.fs)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i64 core) as ints)
(import (vector.vector String core) as strings)

;; Output section kinds.
(define content : i64
  0)
(define group : i64
  1)
(define stack-note : i64
  2)
(define property-note : i64
  3)

(defstruct OutSection
  (name String)
  (kind i64)
  (section-type i64)
  (flags i64)
  (alignment i64)
  (entry-size i64)
  (size i64)
  (data buf.ByteBufBuilder)
  (rela buf.ByteBufBuilder)
  ;; SHF_LINK_ORDER target, or a group's signature symbol key; -1 otherwise.
  (link i64)
  ;; Group flag word and member range, or whether this section's relocations
  ;; belong to a group; and how many inputs contributed a note.
  (info i64)
  (member-start i64)
  (member-count i64)
  (rela-grouped bool)
  (seen i64)
  (mismatch bool))

(defstruct OutSymbol
  (name String)
  (info i64)
  (other i64)
  ;; An output section number, or one of the `undefined`, `absolute` and
  ;; `common` markers below.
  (section i64)
  (value i64)
  (size i64)
  ;; The signature of the group that defines it, "" outside a group.
  (signature String))

(import (vector.vector OutSection core) as outs)
(import (vector.vector OutSymbol core) as syms)

(define undefined : i64
  -1)
(define absolute : i64
  -2)
(define common : i64
  -3)

;; Symbol keys are `index * 4 + tag`: tag 0 names an output section's symbol,
;; 1 a local, 2 a global and 3 the null symbol. Keys become symbol-table
;; indexes only once every input is known.
(define null-key : i64
  3)

(define (key [index : i64] [tag : i64]) : i64
  (+ (* index 4) tag))

(defstruct Partial
  (sections outs.Vec)
  (merged names.Map)
  (locals syms.Vec)
  (globals syms.Vec)
  (global-names names.Map)
  ;; Group members as `section * 2 + rela?`.
  (members ints.Vec)
  (inputs i64)
  ;; ELFOSABI_GNU when any input needs it (IFUNC, unique symbols).
  (osabi i64))

(defenum ResultBytes
  (Ok (__tl_dyn-array u8))
  (Err String))

(define (new) : Partial
  (Partial
    (outs.new)
    (names.with-capacity 64)
    (syms.new)
    (syms.new)
    (names.with-capacity 256)
    (ints.new)
    0
    0))

(define (align [value : i64] [alignment : i64]) : i64
  (if (> alignment 1)
    (* (/ (+ value (- alignment 1)) alignment) alignment)
    value))

(define (fail [path : (& str)] [reason : (& str)]) : graph.Status
  (Err (cat.str-cat (string.copy path) ": " (string.copy reason))))

(define (span-text [bytes : (& b (__tl_dyn-array u8))] [span : (& elf.ElfSpan)]) : String
  (input.span-name bytes span))

(define (push-section! [p : (&mut pl Partial)] [s : OutSection]) : i64
  (outs.push-ref! (&mut p.sections) s)
  (- p.sections.len 1))

(define (out-section
  [name : String]
  [kind : i64]
  [section-type : i64]
  [flags : i64]
  [entry-size : i64]) : OutSection
  (OutSection
    name
    kind
    section-type
    flags
    (if (= kind group)
      4
      1)
    entry-size
    0
    (buf.byte-buf-builder-new)
    (buf.byte-buf-builder-new)
    -1
    0
    0
    0
    false
    0
    false))

;; SHF_GROUP, SHF_LINK_ORDER, compressed and SFrame sections keep their own
;; identity: a compressed body is copied whole, header included.
(define (separate? [s : (& elf.ElfSection)]) : bool
  (or
    (elf.flag? s.flags 512)
    (elf.flag? s.flags 128)
    (elf.flag? s.flags 2048)
    (= s.section-type 1879048180)))

;; Place one input section's bytes in its output section and return the
;; output section number; the input's offset in it goes to `piece`.
(define (place!
  [p : (&mut pl Partial)]
  [bytes : (& b (__tl_dyn-array u8))]
  [s : (& elf.ElfSection)]
  [name : String]
  [piece : (&mut i64)]) : i64
  (let
    [flags : i64 (cast s.flags : i64)]
    [entry : i64 (cast s.entry-size : i64)]
    [merge-key : String
      (cat.str-cat
        (string.copy (& name))
        "\n"
        (string.int->string s.section-type)
        " "
        (string.int->string flags)
        " "
        (string.int->string entry))]
    [k : i64
      (if (separate? s)
        -1
        (names.lookup-value-or
          (names.get-borrowed (& p.merged) (& merge-key))
          -1))]
    (when
      (< k 0)
      (set!
        k
        (push-section! p (out-section name content s.section-type flags entry)))
      (unless (separate? s) (names.insert-ref! (&mut p.merged) merge-key k)))
    (let
      [out : (&mut pl OutSection) (&mut (array-ref p.sections.slots k))]
      [a : i64
        (if (> s.alignment (cast 1 : u64))
          (cast s.alignment : i64)
          1)]
      [at : i64 (align out.size a)]
      [n : i64 (cast s.size : i64)]
      (when (> a out.alignment) (set! out.alignment a))
      (unless
        (= s.section-type 8)
        (obj.compiler-object-layout-push-zeroes!
          (&mut out.data)
          (- at out.size))
        (buf.byte-buf-builder-append-array-range
          (&mut out.data)
          bytes
          (cast s.file-offset : i64)
          n))
      (set! out.size (+ at n))
      (set! (deref piece) at)
      k)))

;; The single `.note.GNU-stack` or `.note.gnu.property` output section.
(define (note!
  [p : (&mut pl Partial)]
  [bytes : (& b (__tl_dyn-array u8))]
  [s : (& elf.ElfSection)]
  [name : String]
  [kind : i64]) : i64
  (let
    [k : i64 -1]
    (for [i (iterator.range 0 p.sections.len)]
      (when (= (array-ref p.sections.slots i).kind kind) (set! k i)))
    (when
      (< k 0)
      (set!
        k
        (push-section!
          p
          (out-section
            name
            kind
            s.section-type
            (bit-and (cast s.flags : i64) 2)
            0)))
      (when
        (= kind property-note)
        (let
          [out : (&mut pl OutSection) (&mut (array-ref p.sections.slots k))]
          (buf.byte-buf-builder-append-array-range
            (&mut out.data)
            bytes
            s.payload.offset
            s.payload.size)
          (set! out.size s.payload.size)
          (set! out.alignment (cast s.alignment : i64)))))
    (let
      [out : (&mut pl OutSection) (&mut (array-ref p.sections.slots k))]
      (+= out.seen 1)
      (if (= kind stack-note)
        (set! out.flags (bit-or out.flags (bit-and (cast s.flags : i64) 4)))
        (unless
          (and
            (= out.size s.payload.size)
            (= out.section-type s.section-type)
            (=
              (cast (bit-and s.flags (cast 2 : u64)) : i64)
              (bit-and out.flags 2))
            (same-bytes? (& out.data.slots) bytes s.payload.offset out.size))
          (set! out.mismatch true)))
      k)))

(define (same-bytes?
  [left : (& l (__tl_dyn-array u8))]
  [right : (& r (__tl_dyn-array u8))]
  [at : i64]
  [n : i64]) : bool
  (for [i (iterator.range 0 n)]
    (unless (= (array-ref left i) (array-ref right (+ at i))) (return false)))
  true)

(define (local? [symbol : (& elf.ElfSymbol)]) : bool
  (match symbol.binding
    [(Local) true]
    [_ false]))

;; A definition's precedence: strong 3, common 2, weak 1, undefined 0.
(define (rank [s : (& OutSymbol)]) : i64
  (cond
    [(= s.section undefined) 0]
    [(= s.section common) 2]
    [(= (shr s.info 4) 2) 1]
    [else 3]))

;; The most constraining non-default visibility of two `st_other` values.
(define (visibility [left : i64] [right : i64]) : i64
  (let
    [a : i64 (bit-and left 3)]
    [b : i64 (bit-and right 3)]
    [v : i64 (cond [(= a 0) b] [(= b 0) a] [(< a b) a] [else b])]
    (bit-or (bit-and left -4) v)))

;; Merge a global into the output table by name and return its key.
(define (merge-global!
  [p : (&mut pl Partial)]
  [path : (& str)]
  [incoming : OutSymbol]
  [result : (&mut i64)]) : graph.Status
  (let
    [g : i64
      (names.lookup-value-or
        (names.get-borrowed (& p.global-names) (& incoming.name))
        -1)]
    (when
      (< g 0)
      (names.insert-ref!
        (&mut p.global-names)
        (string.copy (& incoming.name))
        p.globals.len)
      (set! (deref result) (key p.globals.len 2))
      (syms.push-ref! (&mut p.globals) incoming)
      (return (Ok)))
    (set! (deref result) (key g 2))
    (let
      [old : (&mut pl OutSymbol) (&mut (array-ref p.globals.slots g))]
      [old-rank : i64 (rank old)]
      [new-rank : i64 (rank (& incoming))]
      [other : i64 (visibility old.other incoming.other)]
      (cond
        [(and (= old-rank 2) (= new-rank 2))
          (when (> incoming.size old.size) (set! old.size incoming.size))
          (when (> incoming.value old.value) (set! old.value incoming.value))]
        [(and (= old-rank 0) (= new-rank 0))
          ;; A strong reference outlives a weak one.
          (when (= (shr incoming.info 4) 1) (set! old.info incoming.info))]
        ;; Two strong definitions are one only as copies of one COMDAT group.
        [(and
            (= old-rank 3)
            (= new-rank 3)
            (or
              (string.eq (& old.signature) "")
              (not (string.eq (& old.signature) (& incoming.signature)))))
          (return
            (fail
              path
              (& (cat.str-cat "duplicate symbol: " (string.copy (& old.name))))))]
        [(> new-rank old-rank) (set! (deref old) incoming)]
        [else unit])
      (set! (array-ref p.globals.slots g).other other)
      (Ok))))

(define (symbol-index
  [o : (& o (elf.ElfObject input))]
  [id : (& elf.ElfEntryId)]) : i64
  (+ (array-ref o.sections id.section.index).symbol-start id.index))

;; A group's signature: its symbol's name, or the section a section symbol
;; names.
(define (signature [o : (& o (elf.ElfObject input))] [grp : (& elf.ElfGroup)]) : String
  (let
    [s : (& o elf.ElfSymbol)
      (& (array-ref o.symbols (symbol-index o (& grp.signature))))]
    (match (& s.section)
      [(DefinedSection id)
        (match s.symbol-type
          [(SectionSymbol)
            (span-text o.bytes (& (array-ref o.sections id.index).name))]
          [_ (span-text o.bytes (& s.name))])]
      [_ (span-text o.bytes (& s.name))])))

;; Copy one checked object into the partial link. Every input is checked in
;; full before the caller writes anything.
(define (add-object!
  [p : (&mut pl Partial)]
  [o : (& o (elf.ElfObject input))]
  [path : (& str)]) : graph.Status
  (let
    [count : i64 (array-length o.sections)]
    [smap : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [owners : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [pieces : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [symbols : i64 (array-length o.symbols)]
    [keys : (__tl_dyn-array i64) (__tl_make-array i64 symbols)]
    [deltas : (__tl_dyn-array i64) (__tl_make-array i64 symbols)]
    (unless
      (and (= o.header.flags 0) (= o.header.entry (cast 0 : u64)))
      (return (fail path "unsupported ELF object ABI")))
    (for [i (iterator.range 0 count)]
      (set! (array-ref smap i) -1)
      (set! (array-ref owners i) -1))
    ;; A group's header precedes its members in the output.
    (for [i (iterator.range 0 (array-length o.groups))]
      (let
        [grp : (& o elf.ElfGroup) (& (array-ref o.groups i))]
        [s : (& o elf.ElfSection) (& (array-ref o.sections grp.section.index))]
        (set!
          (array-ref smap grp.section.index)
          (push-section!
            p
            (out-section (span-text o.bytes (& s.name)) group 17 0 4)))
        (set!
          (array-ref p.sections.slots (array-ref smap grp.section.index)).info
          grp.flags)
        (for [j (iterator.range 0 grp.member-count)]
          (set!
            (array-ref
              owners
              (array-ref o.members (+ grp.member-start j)).index)
            i))))
    (for [i (iterator.range 1 count)]
      (let
        [s : (& o elf.ElfSection) (& (array-ref o.sections i))]
        [t : i64 s.section-type]
        [name : String (span-text o.bytes (& s.name))]
        (cond
          [(or (= t 2) (= t 3) (= t 4) (= t 17) (= t 18)) unit]
          ;; SHT_LLVM_ADDRSIG only feeds identical-code folding.
          [(= t 1879002115) (set! (array-ref smap i) -2)]
          [(or
              (not
                (match s.class
                  [(KnownSection) true]
                  [_ false]))
              (= t 11)
              (and (elf.flag? s.flags 64) (!= t 4)))
            (return
              (fail path (& (cat.str-cat "unsupported ELF section: " name))))]
          [s.gnu-stack
            (set! (array-ref smap i) (note! p o.bytes s name stack-note))]
          [(and (= t 7) (string.eq (& name) ".note.gnu.property"))
            (set! (array-ref smap i) (note! p o.bytes s name property-note))]
          [else
            (let
              [at : i64 0]
              (set! (array-ref smap i) (place! p o.bytes s name (&mut at)))
              (set! (array-ref pieces i) at))])))
    (for [i (iterator.range 1 count)]
      (let
        [s : (& o elf.ElfSection) (& (array-ref o.sections i))]
        (when
          (elf.flag? s.flags 128)
          (let
            [k : i64 (array-ref smap i)]
            [target : i64
              (if (and (> s.link 0) (< s.link count))
                (array-ref smap s.link)
                -1)]
            (when
              (or
                (< target 0)
                (!= (array-ref p.sections.slots target).kind content))
              (return
                (fail path "SHF_LINK_ORDER target is not a copied section")))
            (set! (array-ref p.sections.slots k).link target)))))
    ;; Symbols, in file order.
    (for [i (iterator.range 0 symbols)]
      (let
        [s : (& o elf.ElfSymbol) (& (array-ref o.symbols i))]
        [section : i64 undefined]
        [value : i64 (cast s.value : i64)]
        [defined : i64 -1]
        (set! (array-ref keys i) -1)
        (match (& s.section)
          [(Undefined) unit]
          [(Absolute) (set! section absolute)]
          [(CommonSection) (set! section common)]
          [(DefinedSection id)
            (set! defined id.index)
            (set! section (array-ref smap id.index))
            (when (>= section 0) (+= value (array-ref pieces id.index)))]
          [(ReservedSection _)
            (return (fail path "symbol in a reserved section index"))])
        (cond
          [(= s.id.index 0) (set! (array-ref keys i) null-key)]
          [(match s.symbol-type
              [(SectionSymbol) true]
              [_ false])
            (when
              (and
                (>= section 0)
                (= (array-ref p.sections.slots section).kind content))
              (set! (array-ref keys i) (key section 0))
              (set! (array-ref deltas i) (array-ref pieces defined)))]
          ;; GNU as defines an otherwise undefined signature in its group section.
          [(and
              (>= defined 0)
              (or
                (< section 0)
                (and
                  (!= (array-ref p.sections.slots section).kind content)
                  (!= (array-ref p.sections.slots section).kind group))))
            (return
              (fail
                path
                (&
                  (cat.str-cat
                    "symbol in an uncopied section: "
                    (span-text o.bytes (& s.name))))))]
          [(local? s)
            (set! (array-ref keys i) (key p.locals.len 1))
            (syms.push-ref!
              (&mut p.locals)
              (OutSymbol
                (span-text o.bytes (& s.name))
                (le.byte-le-at o.bytes (+ s.id.offset 4))
                s.other
                section
                value
                (cast s.size : i64)
                ""))]
          [else
            (let
              [k : i64 0]
              (try
                (merge-global!
                  p
                  path
                  (OutSymbol
                    (span-text o.bytes (& s.name))
                    (le.byte-le-at o.bytes (+ s.id.offset 4))
                    s.other
                    section
                    value
                    (cast s.size : i64)
                    (if (and (>= defined 0) (>= (array-ref owners defined) 0))
                      (signature
                        o
                        (& (array-ref o.groups (array-ref owners defined))))
                      ""))
                  (&mut k)))
              (set! (array-ref keys i) k))])))
    ;; Relocations keep their records; offsets, symbols and section-symbol
    ;; addends move with the merged sections.
    (for [i (iterator.range 0 (array-length o.relocations))]
      (let
        [r : (& o elf.ElfRelocation) (& (array-ref o.relocations i))]
        [k : i64 (array-ref smap r.target.index)]
        [sym : i64 (symbol-index o (& r.symbol))]
        [target : i64 (array-ref keys sym)]
        (match r.kind
          [(UnknownRelocation number)
            (return
              (fail
                path
                (&
                  (cat.str-cat
                    "unknown relocation type "
                    (string.int->string number)))))]
          [_ unit])
        (when
          (or (< k 0) (!= (array-ref p.sections.slots k).kind content))
          (return (fail path "relocation against an uncopied section")))
        (when
          (< target 0)
          (return (fail path "relocation symbol has no output symbol")))
        (let
          [out : (&mut pl OutSection) (&mut (array-ref p.sections.slots k))]
          (le.push-u64!
            (&mut out.rela)
            (+ (cast r.offset : i64) (array-ref pieces r.target.index)))
          (le.push-u64! (&mut out.rela) (bit-or (shl target 32) r.number))
          (le.push-u64! (&mut out.rela) (+ r.addend (array-ref deltas sym))))))
    ;; Group members and signatures, once every member has a section.
    (for [i (iterator.range 0 (array-length o.groups))]
      (let
        [grp : (& o elf.ElfGroup) (& (array-ref o.groups i))]
        [k : i64 (array-ref smap grp.section.index)]
        [signature : i64 (array-ref keys (symbol-index o (& grp.signature)))]
        [start : i64 p.members.len]
        (when
          (< signature 0)
          (return (fail path "group signature has no output symbol")))
        (for [j (iterator.range 0 grp.member-count)]
          (let
            [m : i64 (array-ref o.members (+ grp.member-start j)).index]
            [s : (& o elf.ElfSection) (& (array-ref o.sections m))]
            [mapped : i64 (array-ref smap m)]
            (cond
              [(and (elf.flag? s.flags 512) (>= mapped 0))
                (ints.push-ref! (&mut p.members) (* mapped 2))]
              [(and
                (= s.section-type 4)
                (elf.flag? (array-ref o.sections s.info).flags 512)
                (>= (array-ref smap s.info) 0))
                (set!
                  (array-ref p.sections.slots (array-ref smap s.info)).rela-grouped
                  true)
                (ints.push-ref!
                  (&mut p.members)
                  (+ (* (array-ref smap s.info) 2) 1))]
              [else (return (fail path "unsupported section group member"))])))
        (let
          [out : (&mut pl OutSection) (&mut (array-ref p.sections.slots k))]
          (set! out.link signature)
          (set! out.member-start start)
          (set! out.member-count (- p.members.len start)))))
    (when (> o.header.osabi p.osabi) (set! p.osabi o.header.osabi))
    (+= p.inputs 1)
    (Ok)))

;; Read `bytes` with the static linker's checked request and add them.
(define (add!
  [p : (&mut pl Partial)]
  [bytes : (& b (__tl_dyn-array u8))]
  [path : (& str)]) : graph.Status
  (with
    ([scratch (arena.make) arena.destroy-safe!])
    (let
      [parsed
        (in-arena
          scratch
          (elf.read-object bytes (& (input.compiler-request p.inputs))))]
      (match parsed
        [(ReadObject o) (add-object! p (& o) path)]
        [(ReadFailed error)
          (let
            [g : graph.Graph (graph.new)]
            (match (input.read-error (&mut g) (& error) path -1 0)
              [(Err why) (fail path (& why))]
              [(Ok) (Ok)]))]))))

(define (kept? [p : (& pl Partial)] [s : (& OutSection)]) : bool
  (cond
    [(= s.kind stack-note) (= s.seen p.inputs)]
    [(= s.kind property-note) (and (= s.seen p.inputs) (not s.mismatch))]
    [else true]))

(define (push-name! [names : (&mut buf.ByteBufBuilder)] [name : (& str)]) : i64
  (let
    [at : i64 names.len]
    (encode.compiler-object-elf-push-shstrtab-name! names name)
    at))

(define (section-index [headers : (& h (__tl_dyn-array i64))] [section : i64]) : i64
  (cond
    [(>= section 0) (array-ref headers section)]
    [(= section absolute) 65521]
    [(= section common) 65522]
    [else 0]))

(define (push-symbol!
  [table : (&mut buf.ByteBufBuilder)]
  [names : (&mut buf.ByteBufBuilder)]
  [headers : (& h (__tl_dyn-array i64))]
  [s : (& OutSymbol)]) : unit
  (encode.push-symbol!
    table
    (if (string.eq (& s.name) "")
      0
      (push-name! names (& s.name)))
    s.info
    s.other
    (section-index headers s.section)
    s.value
    s.size))

;; Lay out and encode the ET_REL file.
(define (finish [p : (& pl Partial)]) : ResultBytes
  (let
    [n : i64 p.sections.len]
    [headers : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [section-symbols : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [rela-headers : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [next : i64 1]
    [symbol-count : i64 1]
    (for [k (iterator.range 0 n)]
      (let
        [s : (& pl OutSection) (& (array-ref p.sections.slots k))]
        (set! (array-ref headers k) 0)
        (set! (array-ref section-symbols k) 0)
        (when
          (kept? p s)
          (set! (array-ref headers k) next)
          (+= next 1)
          (when
            (= s.kind content)
            (set! (array-ref section-symbols k) symbol-count)
            (+= symbol-count 1)))))
    (for [k (iterator.range 0 n)]
      (set! (array-ref rela-headers k) 0)
      (when
        (> (array-ref p.sections.slots k).rela.len 0)
        (set! (array-ref rela-headers k) next)
        (+= next 1)))
    (let
      [symtab : i64 next]
      [section-count : i64 (+ next 2)]
      [first-local : i64 symbol-count]
      [first-global : i64 (+ symbol-count p.locals.len)]
      [strings : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
      [table : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
      [shdrs : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
      [out : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
      (when
        (>= section-count 65280)
        (return (Err "partial link exceeds 65279 output sections")))
      (buf.byte-buf-builder-push (&mut strings) (cast 0 : u8))
      (obj.compiler-object-layout-push-zeroes! (&mut table) 24)
      (for [k (iterator.range 0 n)]
        (when
          (> (array-ref section-symbols k) 0)
          (encode.push-symbol! (&mut table) 0 3 0 (array-ref headers k) 0 0)))
      (for [i (iterator.range 0 p.locals.len)]
        (push-symbol!
          (&mut table)
          (&mut strings)
          (& headers)
          (& (array-ref p.locals.slots i))))
      (for [i (iterator.range 0 p.globals.len)]
        (push-symbol!
          (&mut table)
          (&mut strings)
          (& headers)
          (& (array-ref p.globals.slots i))))
      ;; File order: ELF header, section bytes, groups, relocations, symbols,
      ;; strings, section headers.
      (obj.compiler-object-layout-push-zeroes! (&mut out) 64)
      (obj.compiler-object-layout-push-zeroes! (&mut shdrs) 64)
      (for [k (iterator.range 0 n)]
        (let
          [s : (& pl OutSection) (& (array-ref p.sections.slots k))]
          (when
            (kept? p s)
            (let
              [at : i64 (align out.len s.alignment)]
              [link : i64 0]
              [info : i64 0]
              [size : i64 s.size]
              (obj.compiler-object-layout-push-zeroes!
                (&mut out)
                (- at out.len))
              (cond
                [(= s.kind group)
                  (set! link symtab)
                  (set!
                    info
                    (resolve-key
                      (& section-symbols)
                      first-local
                      first-global
                      s.link))
                  (set! size (* 4 (+ 1 s.member-count)))
                  (le.push-u32! (&mut out) s.info)
                  (for [j (iterator.range 0 s.member-count)]
                    (let
                      [m : i64 (array-ref p.members.slots (+ s.member-start j))]
                      (le.push-u32!
                        (&mut out)
                        (if (= (bit-and m 1) 1)
                          (array-ref rela-headers (shr m 1))
                          (array-ref headers (shr m 1))))))]
                [(!= s.section-type 8)
                  (buf.byte-buf-builder-append-array-range
                    (&mut out)
                    (& s.data.slots)
                    0
                    s.data.len)]
                [else unit])
              (when
                (>= s.link 0)
                (when (!= s.kind group) (set! link (array-ref headers s.link))))
              (encode.compiler-object-elf-push-section-header!
                (&mut shdrs)
                (push-name! (&mut strings) (& s.name))
                s.section-type
                s.flags
                0
                at
                size
                link
                info
                s.alignment
                s.entry-size)))))
      (for [k (iterator.range 0 n)]
        (let
          [s : (& pl OutSection) (& (array-ref p.sections.slots k))]
          (when
            (> s.rela.len 0)
            (let
              [at : i64 (align out.len 8)]
              (obj.compiler-object-layout-push-zeroes!
                (&mut out)
                (- at out.len))
              (for [j (iterator.range 0 (/ s.rela.len 24))]
                (let
                  [row : i64 (* j 24)]
                  [info : i64 (le.read-u64 (& s.rela.slots) (+ row 8))]
                  (le.push-u64! (&mut out) (le.read-u64 (& s.rela.slots) row))
                  (le.push-u64!
                    (&mut out)
                    (bit-or
                      (shl
                        (resolve-key
                          (& section-symbols)
                          first-local
                          first-global
                          (shr info 32))
                        32)
                      (bit-and info 4294967295)))
                  (le.push-u64!
                    (&mut out)
                    (le.read-u64 (& s.rela.slots) (+ row 16)))))
              (encode.compiler-object-elf-push-section-header!
                (&mut shdrs)
                (push-name!
                  (&mut strings)
                  (& (cat.str-cat ".rela" (string.copy (& s.name)))))
                4
                (if s.rela-grouped
                  576
                  64)
                0
                at
                s.rela.len
                symtab
                (array-ref headers k)
                8
                24)))))
      (let
        [sym-at : i64 (align out.len 8)]
        [symtab-name : i64 (push-name! (&mut strings) ".symtab")]
        [strtab-name : i64 (push-name! (&mut strings) ".strtab")]
        (obj.compiler-object-layout-push-zeroes! (&mut out) (- sym-at out.len))
        (buf.byte-buf-builder-append-array-range
          (&mut out)
          (& table.slots)
          0
          table.len)
        (encode.compiler-object-elf-push-section-header!
          (&mut shdrs)
          symtab-name
          2
          0
          0
          sym-at
          table.len
          (+ symtab 1)
          first-global
          8
          24)
        (encode.compiler-object-elf-push-section-header!
          (&mut shdrs)
          strtab-name
          3
          0
          0
          out.len
          strings.len
          0
          0
          1
          0)
        (buf.byte-buf-builder-append-array-range
          (&mut out)
          (& strings.slots)
          0
          strings.len)
        (let
          [sh-at : i64 (align out.len 8)]
          (obj.compiler-object-layout-push-zeroes! (&mut out) (- sh-at out.len))
          (buf.byte-buf-builder-append-array-range
            (&mut out)
            (& shdrs.slots)
            0
            shdrs.len)
          (let
            [bytes : (__tl_dyn-array u8)
              (buf.byte-buf-builder-finish-array (& out))]
            (header! (&mut bytes) p.osabi sh-at section-count)
            (Ok bytes)))))))

(define (resolve-key
  [section-symbols : (& s (__tl_dyn-array i64))]
  [first-local : i64]
  [first-global : i64]
  [k : i64]) : i64
  (let
    [index : i64 (shr k 2)]
    (match (bit-and k 3)
      [0 (array-ref section-symbols index)]
      [1 (+ first-local index)]
      [2 (+ first-global index)]
      [_ 0])))

(define (header!
  [out : (&mut (__tl_dyn-array u8))]
  [osabi : i64]
  [section-offset : i64]
  [section-count : i64]) : unit
  (le.set-u32! out 0 1179403647)
  (set! (array-ref (deref out) 4) (cast 2 : u8))
  (set! (array-ref (deref out) 5) (cast 1 : u8))
  (set! (array-ref (deref out) 6) (cast 1 : u8))
  (set! (array-ref (deref out) 7) (cast osabi : u8))
  (le.set-u16! out 16 1)
  (le.set-u16! out 18 62)
  (le.set-u32! out 20 1)
  (le.set-u64! out 40 section-offset)
  (le.set-u16! out 52 64)
  (le.set-u16! out 58 64)
  (le.set-u16! out 60 section-count)
  (le.set-u16! out 62 (- section-count 1)))

(define (read-input [path : (& str)]) : ResultBytes
  (when
    (> (fs.file-size-status path) input.max-input)
    (return
      (Err
        (cat.str-cat (string.copy path) ": ELF object exceeds reader capacity"))))
  (match (io.try-read-file path)
    [(ErrIoBytes _) (Err (input.read-failure path))]
    [(OkIoBytes contents)
      (let
        [owned : byte_buf.ByteBuf contents]
        (input.whole-file! (&mut owned))
        (Ok owned.slots))]))

;; Partial-link `paths`, in order, into a new ET_REL file at `output`. Every
;; input is read and checked before the output is created.
(define (add-path! [p : (&mut Partial)] [path : (& str)]) : graph.Status
  (match (read-input path)
    [(Err why) (Err why)]
    [(Ok bytes) (add! p (& bytes) path)]))

(define (link-relocatable [paths : (& strings.Vec)] [output : (& str)]) : graph.Status
  (let
    [p : Partial (new)]
    (when
      (= paths.len 0)
      (return (Err "partial link needs at least one input")))
    (for [i (iterator.range 0 paths.len)]
      (try (add-path! (&mut p) (& (array-ref paths.slots i)))))
    (match (finish (& p))
      [(Err why) (Err why)]
      [(Ok bytes)
        (let
          [out : byte_buf.ByteBuf (byte_buf.from-array bytes)]
          (static.publish output (byte_buf.as-bytes (& out))))])))