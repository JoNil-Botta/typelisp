;; One section per output class. String offsets in symbols and section headers
;; refer to the same table. Input locals precede the resolved global winners.
(import linker_elf_static_dwarf_profile as dwarf)
(import linker_elf_static_layout as layout)
(import linker_elf_static_build_id as build_id)
(import linker_elf_static_input as input)
(import linker_static_graph as graph)
(import compiler_object_elf as elf)
(import compiler_object_layout as obj)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.string)

(defstruct Tables
  (names buf.ByteBufBuilder)
  (symbols buf.ByteBufBuilder)
  (headers buf.ByteBufBuilder)
  (sym-off i64)
  (str-off i64)
  (sh-off i64)
  (end i64))

(defenum ResultTables
  (Ok Tables)
  (Err String))

(define (intern! [b : (&mut buf.ByteBufBuilder)] [name : (& str)]) : i64
  (let
    [offset : i64 b.len]
    (elf.compiler-object-elf-push-shstrtab-name! b name)
    offset))

(define (symbol!
  [t : (&mut Tables)]
  [g : (& g graph.Graph)]
  [p : (& layout.Plan)]
  [i : i64]) : unit
  (let
    [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots i))]
    [section : i64 sym.section]
    [value : i64 sym.value]
    [index : i64 0]
    (when
      (or
        (string.eq (& sym.name) "")
        (and sym.global (!= (graph.resolved g i) i)))
      (return unit))
    (cond
      [(>= section 0)
        (let
          [s : (& g graph.LinkSection) (& (array-ref g.sections.slots section))]
          (unless (graph.section-live? g s) (return unit))
          (set! index s.class)
          (+=
            value
            (if sym.tls
              (- s.offset (array-ref p.ranges input.tbss).start)
              (+ layout.image-base s.offset))))]
      [(= section graph.absolute) (set! index 65521)]
      [(> (layout.boundary-class section) 0)
        (set! index (layout.boundary-class section))
        (set! value (layout.boundary-address p section))]
      [else (return unit)])
    (let
      [name : i64 (intern! (&mut t.names) (& sym.name))]
      (le.push-u32! (&mut t.symbols) name)
      (buf.byte-buf-builder-push (&mut t.symbols) (cast sym.info : u8))
      (buf.byte-buf-builder-push (&mut t.symbols) (cast sym.other : u8))
      (le.push-u16! (&mut t.symbols) index)
      (le.push-u64! (&mut t.symbols) value)
      (le.push-u64! (&mut t.symbols) sym.size))))

(define (build [g : (&mut graph.Graph)] [p : (& p layout.Plan)]) : ResultTables
  (unless g.winners-current (return (Err "stale static ELF symbol winners")))
  (let
    [t : Tables
      (Tables
        (buf.byte-buf-builder-new)
        (buf.byte-buf-builder-new)
        (buf.byte-buf-builder-new)
        0
        0
        0
        0)]
    [names : (Array String 12)
      (array
        ""
        ".text"
        ".rodata"
        "tl_abort_sites"
        ".data"
        ".bss"
        ".tbss"
        "tl_backtrace_map_data"
        "tl_backtrace_string_data"
        ".eh_frame"
        ".eh_frame_hdr"
        ".sframe")]
    [flags : (Array i64 12) (array 0 6 2 2 3 3 1027 2 2 2 2 2)]
    [first-global : i64 0]
    (buf.byte-buf-builder-push (&mut t.names) (cast 0 : u8))
    (obj.compiler-object-layout-push-zeroes! (&mut t.headers) 64)
    (obj.compiler-object-layout-push-zeroes! (&mut t.symbols) 24)
    (for [pass (iterator.range 0 2)]
      (when (= pass 1) (set! first-global (/ t.symbols.len 24)))
      (for [i (iterator.range 0 g.symbols.len)]
        (when
          (= (array-ref g.symbols.slots i).global (= pass 1))
          (symbol! (&mut t) g p i))))
    (for [i (iterator.range 1 (+ 1 (layout.last-class p)))]
      (let
        [range : (& p layout.Range) (& (array-ref p.ranges i))]
        [a : i64
          (if (> range.alignment 0)
            range.alignment
            1)]
        [nobits? : bool (or (= i input.bss) (= i input.tbss))]
        [offset : i64
          (if nobits?
            (layout.align (array-ref p.ranges input.data).end a)
            range.start)]
        [name : i64 (intern! (&mut t.names) (& (array-ref names i)))]
        (elf.compiler-object-elf-push-section-header!
          (&mut t.headers)
          name
          (layout.section-type i)
          (array-ref flags i)
          (+ layout.image-base range.start)
          offset
          (- range.end range.start)
          0
          0
          a
          0)))
    (let
      [note : i64 (+ 64 (* 56 p.headers))]
      [note-name : i64 (intern! (&mut t.names) (& build_id.note-name))]
      [sym-name : i64 (intern! (&mut t.names) ".symtab")]
      [str-name : i64 (intern! (&mut t.names) ".strtab")]
      (elf.compiler-object-elf-push-section-header!
        (&mut t.headers)
        note-name
        7
        2
        (+ layout.image-base note)
        note
        build_id.note-size
        0
        0
        build_id.note-alignment
        0)
      (let
        [cursor (array-ref p.ranges input.data).end]
        (for [i (iterator.range 0 (array-length p.debug))]
          (let
            [part : (& p layout.DebugSection) (& (array-ref p.debug i))]
            [n (array-length part.bytes)]
            (elf.compiler-object-elf-push-section-header!
              (&mut t.headers)
              (intern! (&mut t.names) (& (dwarf.name part.slot)))
              1
              0
              0
              cursor
              n
              0
              0
              1
              0)
            (+= cursor n)))
        (set! t.sym-off (layout.align cursor 8))
        (set! t.str-off (+ t.sym-off t.symbols.len)))
      (elf.compiler-object-elf-push-section-header!
        (&mut t.headers)
        sym-name
        2
        0
        0
        t.sym-off
        t.symbols.len
        (+ (+ (layout.last-class p) 3) (array-length p.debug))
        first-global
        8
        24)
      (elf.compiler-object-elf-push-section-header!
        (&mut t.headers)
        str-name
        3
        0
        0
        t.str-off
        t.names.len
        0
        0
        1
        0))
    (set! t.sh-off (layout.align (+ t.str-off t.names.len) 8))
    (set! t.end (+ t.sh-off t.headers.len))
    (when
      (> t.end layout.max-image)
      (return
        (Err (graph.capacity! g "static ELF metadata exceeds layout limit"))))
    (Ok t)))

(define (install!
  [out : (&mut (__tl_dyn-array u8))]
  [t : (& Tables)]
  [p : (& p layout.Plan)]) : unit
  (let
    [cursor (array-ref p.ranges input.data).end]
    (for [i (iterator.range 0 (array-length p.debug))]
      (let
        [part : (& p layout.DebugSection) (& (array-ref p.debug i))]
        [n (array-length part.bytes)]
        (obj.compiler-object-layout-copy-bytes! out cursor (& part.bytes) 0 n)
        (+= cursor n))))
  (le.set-u64! out 40 t.sh-off)
  (le.set-u16! out 58 64)
  (le.set-u16! out 60 (/ t.headers.len 64))
  (le.set-u16! out 62 (- (/ t.headers.len 64) 1))
  (obj.compiler-object-layout-copy-bytes!
    out
    t.sym-off
    (& t.symbols.slots)
    0
    t.symbols.len)
  (obj.compiler-object-layout-copy-bytes!
    out
    t.str-off
    (& t.names.slots)
    0
    t.names.len)
  (obj.compiler-object-layout-copy-bytes!
    out
    t.sh-off
    (& t.headers.slots)
    0
    t.headers.len))