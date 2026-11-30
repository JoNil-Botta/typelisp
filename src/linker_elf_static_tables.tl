;; One section per output class. String offsets in symbols and section headers
;; refer to the same table. Input locals precede the resolved global winners.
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
        (and sym.global (!= (graph.winner g i) i)))
      (return unit))
    (cond
      [(>= section 0)
        (let
          [s : (& g graph.LinkSection) (& (array-ref g.sections.slots section))]
          (unless s.live (return unit))
          (set! index s.class)
          (+=
            value
            (if sym.tls
              (- s.offset (array-ref p.ranges input.tbss).start)
              (+ layout.image-base s.offset))))]
      [(= section graph.absolute) (set! index 65521)]
      [(or (= section input.first-row) (= section input.past-rows))
        (set! index input.abort-rows)
        (set!
          value
          (+
            layout.image-base
            (if (= section input.first-row)
              (array-ref p.ranges index).start
              (array-ref p.ranges index).end)))]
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
    [names : (Array String 7)
      (array "" ".text" ".rodata" "tl_abort_sites" ".data" ".bss" ".tbss")]
    [flags : (Array i64 7) (array 0 6 2 2 3 3 1027)]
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
    (set! t.sym-off (layout.align (array-ref p.ranges input.data).end 8))
    (set! t.str-off (+ t.sym-off t.symbols.len))
    (for [i (iterator.range 1 7)]
      (let
        [range : (& p layout.Range) (& (array-ref p.ranges i))]
        [a : i64
          (if (> range.alignment 0)
            range.alignment
            1)]
        [nobits? : bool (>= i input.bss)]
        [offset : i64
          (if nobits?
            (layout.align (array-ref p.ranges input.data).end a)
            range.start)]
        [name : i64 (intern! (&mut t.names) (& (array-ref names i)))]
        (elf.compiler-object-elf-push-section-header!
          (&mut t.headers)
          name
          (if nobits?
            8
            1)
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
      (elf.compiler-object-elf-push-section-header!
        (&mut t.headers)
        sym-name
        2
        0
        0
        t.sym-off
        t.symbols.len
        9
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

(define (install! [out : (&mut (__tl_dyn-array u8))] [t : (& Tables)]) : unit
  (le.set-u64! out 40 t.sh-off)
  (le.set-u16! out 58 64)
  (le.set-u16! out 60 10)
  (le.set-u16! out 62 9)
  (buf.byte-buf-builder-copy-array-range-into
    out
    t.sym-off
    (& t.symbols.slots)
    0
    t.symbols.len)
  (buf.byte-buf-builder-copy-array-range-into
    out
    t.str-off
    (& t.names.slots)
    0
    t.names.len)
  (buf.byte-buf-builder-copy-array-range-into
    out
    t.sh-off
    (& t.headers.slots)
    0
    t.headers.len))