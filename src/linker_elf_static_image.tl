;; Layout and relocate the selected graph for TypeLisp's non-PIE syscall ABI.
(import compiler_object_layout as object_layout)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_elf_static_input as input)
(import linker_elf_static_dwarf as dwarf)
(import linker_elf_static_backtrace as backtrace)
(import linker_elf_static_unwind as unwind)
(import linker_elf_static_sframe as sframe)
(import stdlib.iterator)
(import stdlib.byte_le as le)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import linker_elf_static_layout as plan)
(import linker_elf_static_tables as tables)
(import linker_elf_static_verify as verify)
(import linker_elf_static_build_id as build_id)

(defenum ResultImage
  (Ok (__tl_dyn-array u8))
  (Err String))

(define (patch!
  [written : (&mut (__tl_dyn-array u8))]
  [out : (&mut (__tl_dyn-array u8))]
  [g : (& g graph.Graph)]
  [p : (& p plan.Plan)]
  [s : (& graph.LinkSection)]
  [r : (& graph.LinkEdge)]) : graph.Status
  (let
    [idx : i64 (graph.resolved g r.symbol)]
    [value : i64 0]
    [tls : bool false]
    [width : i64
      (if (= r.kind 1)
        8
        4)]
    [place : i64 (+ s.offset r.offset)]
    (unless
      (and
        (<= s.class input.data)
        (>= r.offset 0)
        (<= r.offset (- s.size width)))
      (return (Err "relocation field outside file-backed section")))
    ;; This row has only independent RELA fields. Composed or overlapping
    ;; writes would make the result depend on traversal order. A field of at
    ;; most 8 bytes spans at most two bitmap bytes, checked as one window.
    (let
      [slot : i64 (/ place 8)]
      [mask : i64 (shl (- (shl 1 width) 1) (% place 8))]
      [prior : i64 (le.read-u16 written slot)]
      (when
        (!= (bit-and prior mask) 0)
        (return (Err "overlapping static ELF relocations")))
      (le.set-u16! written slot (bit-or prior mask)))
    (if (< idx 0)
      ;; graph.check-defined! has already rejected undefined strong symbols.
      (unless
        (array-ref g.symbols.slots r.symbol).weak
        (return
          (Err
            (cat.str-cat
              "internal error: unchecked undefined reference to "
              (string.copy (& (array-ref g.symbols.slots r.symbol).name))))))
      (let
        [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots idx))]
        (set! tls sym.tls)
        (set! value sym.value)
        (cond
          [(>= sym.section 0)
            (let
              [sec : (& g graph.LinkSection)
                (& (array-ref g.sections.slots sym.section))]
              (unless
                (and
                  (graph.section-live? g sec)
                  (= tls (= sec.class input.tbss)))
                (return (Err "invalid relocation symbol section")))
              (+= value (+ plan.image-base sec.offset)))]
          [(> (plan.boundary-class sym.section) 0)
            (set! value (plan.boundary-address p sym.section))]
          [(= sym.section graph.absolute)
            (when
              (< value 0)
              (return (Err "absolute symbol exceeds address range")))]
          [else (return (Err "undefined local relocation symbol"))])))
    (unless (= tls (= r.kind 23)) (return (Err "TLS relocation type mismatch")))
    (cond
      [(or (= r.kind 2) (= r.kind 4)) (-= value (+ plan.image-base place))]
      [(= r.kind 23)
        (let
          [range : (& p plan.Range) (& (array-ref p.ranges input.tbss))]
          (-=
            value
            (+
              plan.image-base
              (+
                range.start
                (plan.align (- range.end range.start) range.alignment)))))]
      [(or (= r.kind 1) (= r.kind 10) (= r.kind 11)) unit]
      [else
        (return
          (Err
            (cat.str-cat
              "unsupported static ELF relocation "
              (string.int->string r.kind))))])
    (if (= width 8)
      (begin
        ;; S is nonnegative. An unsigned 64-bit result may use the high bit.
        (when (< r.addend (- 0 value)) (return (Err "R_X86_64_64 underflow")))
        (le.set-u64!
          out
          place
          (cast (+ (cast value : u64) (cast r.addend : u64)) : i64)))
      (let
        [low : i64
          (if (= r.kind 10)
            0
            -2147483648)]
        [high : i64
          (if (= r.kind 10)
            4294967295
            2147483647)]
        ;; Check the sum before adding even an INT64_MIN/MAX RELA addend.
        (when
          (or
            (and (> r.addend 0) (> value (- 9223372036854775807 r.addend)))
            (and (< r.addend 0) (< value (- -9223372036854775808 r.addend))))
          (return (Err "static ELF relocation overflow")))
        (let
          [result : i64 (+ value r.addend)]
          (when
            (or (< result low) (> result high))
            (return (Err "static ELF relocation overflow")))
          (le.set-u32! out place result))))
    (Ok)))

(define (phdr!
  [out : (&mut (__tl_dyn-array u8))]
  [i : i64]
  [kind : i64]
  [flags : i64]
  [off : i64]
  [addr : i64]
  [file-size : i64]
  [mem-size : i64]
  [alignment : i64]) : unit
  (let
    [at : i64 (+ 64 (* 56 i))]
    (le.set-u32! out at kind)
    (le.set-u32! out (+ at 4) flags)
    (le.set-u64! out (+ at 8) off)
    (le.set-u64! out (+ at 16) addr)
    (le.set-u64! out (+ at 24) addr)
    (le.set-u64! out (+ at 32) file-size)
    (le.set-u64! out (+ at 40) mem-size)
    (le.set-u64! out (+ at 48) alignment)))

(define (headers! [out : (&mut (__tl_dyn-array u8))] [p : (& p plan.Plan)]) : unit
  (let
    [text : (& p plan.Range) (& (array-ref p.ranges input.code))]
    [data : (& p plan.Range) (& (array-ref p.ranges input.data))]
    [tls : (& p plan.Range) (& (array-ref p.ranges input.tbss))]
    (le.set-u32! out 0 1179403647)
    (set! (array-ref out 4) (cast 2 : u8))
    (set! (array-ref out 5) (cast 1 : u8))
    (set! (array-ref out 6) (cast 1 : u8))
    (le.set-u16! out 16 2)
    (le.set-u16! out 18 62)
    (le.set-u32! out 20 1)
    (le.set-u64! out 24 p.entry)
    (le.set-u64! out 32 64)
    (le.set-u16! out 52 64)
    (le.set-u16! out 54 56)
    (le.set-u16! out 56 p.headers)
    (phdr!
      out
      0
      6
      4
      64
      (+ plan.image-base 64)
      (* p.headers 56)
      (* p.headers 56)
      8)
    (phdr!
      out
      1
      1
      4
      0
      plan.image-base
      (array-ref p.ranges input.abort-rows).end
      (array-ref p.ranges input.abort-rows).end
      plan.page)
    (phdr!
      out
      2
      1
      5
      text.start
      (+ plan.image-base text.start)
      (- text.end text.start)
      (- text.end text.start)
      plan.page)
    (phdr!
      out
      3
      1
      6
      data.start
      (+ plan.image-base data.start)
      (- data.end data.start)
      (- tls.end data.start)
      plan.page)
    (phdr! out 4 1685382481 6 0 0 0 0 16)
    (let
      [note : i64 (+ 64 (* 56 p.headers))]
      (phdr!
        out
        5
        4
        4
        note
        (+ plan.image-base note)
        build_id.note-size
        build_id.note-size
        build_id.note-alignment)
      (build_id.write-note! out note))
    (let
      [index : (& p plan.Range) (& (array-ref p.ranges input.unwind-index))]
      [table : (& p plan.Range) (& (array-ref p.ranges input.sframe))]
      ;; Unlike GNU ld 2.47, whose PT_GNU_SFRAME spans the input table sizes,
      ;; the segment describes exactly the emitted merged bytes.
      (when
        (> table.alignment 0)
        (phdr!
          out
          (- p.headers 1)
          plan.gnu-sframe
          4
          table.start
          (+ plan.image-base table.start)
          (- table.end table.start)
          (- table.end table.start)
          table.alignment))
      (when
        (> index.alignment 0)
        (phdr!
          out
          (-
            p.headers
            (if (> table.alignment 0)
              2
              1))
          plan.gnu-eh-frame
          4
          index.start
          (+ plan.image-base index.start)
          (- index.end index.start)
          (- index.end index.start)
          index.alignment)))
    (when
      (> tls.alignment 0)
      (phdr!
        out
        6
        7
        4
        (plan.align data.end tls.alignment)
        (+ plan.image-base tls.start)
        0
        (- tls.end tls.start)
        tls.alignment))))

(define (provide-boundary!
  [g : (&mut graph.Graph)]
  [name : String]
  [boundary : i64]) : graph.Status
  (let
    [prior : i64 (graph.global g (& name))]
    (when
      (and (>= prior 0) (!= (plan.boundary-class boundary) input.abort-rows))
      (return
        (Err (cat.str-cat "conflicting linker boundary definition: " name))))
    (if (or
      (= prior graph.undefined)
      (= prior graph.weak-undefined)
      ;; Only the backtrace tables define their boundaries unreferenced.
      (and
        (= prior graph.absent)
        (or
          (= (plan.boundary-class boundary) input.backtrace-map)
          (= (plan.boundary-class boundary) input.backtrace-strings))))
      (graph.add-symbol!
        g
        (graph.LinkSymbol name boundary 0 true false false false 16 2 0))
      (Ok))))

(define (plan-selected! [g : (&mut g graph.Graph)] [entry : i64]) : plan.ResultPlan
  (try (backtrace.prepare! g))
  (let
    [frames : unwind.Prepared (try (unwind.prepare! g))]
    [tables : sframe.Prepared (try (sframe.prepare! g))]
    [p : plan.Plan (try (plan.plan! g entry))]
    (try
      (unwind.relocate!
        g
        (array-ref p.ranges input.code).start
        plan.image-base
        (& frames)))
    (try
      (sframe.relocate!
        g
        (array-ref p.ranges input.code).start
        plan.image-base
        tables))
    ;; With start-stop-gc the reference cannot root the rows. Only a
    ;; surviving output table can provide either boundary symbol.
    (when
      (> (array-ref p.ranges input.abort-rows).alignment 0)
      (try (provide-boundary! g "__start_tl_abort_sites" input.first-row))
      (try (provide-boundary! g "__stop_tl_abort_sites" input.past-rows)))
    (when
      (> (array-ref p.ranges input.backtrace-map).alignment 0)
      (try
        (provide-boundary! g "__start_tl_backtrace_map_data" input.first-map))
      (try (provide-boundary! g "__stop_tl_backtrace_map_data" input.past-map))
      (try
        (provide-boundary!
          g
          "__start_tl_backtrace_string_data"
          input.first-string))
      (try
        (provide-boundary!
          g
          "__stop_tl_backtrace_string_data"
          input.past-string)))
    ;; Start code walks each array between its boundaries, which exist (equal
    ;; when the array is empty) whenever an input refers to them.
    (for [kind (iterator.range 0 3)]
      (let
        [prefix : String
          (match kind
            [0 "__preinit_array_"]
            [1 "__init_array_"]
            [_ "__fini_array_"])]
        (try
          (provide-boundary!
            g
            (cat.str-cat (string.copy prefix) "start")
            (input.array-first kind)))
        (try
          (provide-boundary!
            g
            (cat.str-cat prefix "end")
            (- (input.array-first kind) 1)))))
    (try (dwarf.prepare! g (&mut p)))
    ;; Boundary definitions are the last symbols of the link.
    (graph.resolve-winners! g)
    (try (graph.check-defined! g))
    (Ok p)))

(define (emit
  [g : (& g graph.Graph)]
  [p : (& plan.Plan)]
  [metadata : (& tables.Tables)]) : ResultImage
  (unless g.winners-current (return (Err "stale static ELF symbol winners")))
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 metadata.end)]
    [written
      : (__tl_dyn-array u8)
      ;; One pad byte keeps the two-byte window of `patch!` in range.
      (__tl_make-array u8 (+ (/ (+ (array-ref p.ranges input.data).end 7) 8) 1))]
    (headers! (&mut out) p)
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          (graph.section-live? g s)
          (when
            (> (array-length s.bytes) 0)
            (object_layout.compiler-object-layout-copy-bytes!
              (&mut out)
              s.offset
              (& s.bytes)
              0
              s.size))
          (let
            [e : i64 s.first-edge]
            (while (>= e 0)
              (try
                (patch!
                  (&mut written)
                  (&mut out)
                  g
                  p
                  s
                  (& (array-ref g.edges.slots e))))
              (set! e (array-ref g.edges.slots e).next))))))
    (backtrace.relocate! (&mut out) g p)
    (tables.install! (&mut out) metadata p)
    (Ok out)))

(define (render!
  [g : (&mut g graph.Graph)]
  [entry-name : (& str)]
  [policy : build_id.Policy]
  [manifest : (& bytes)]
  [profile : (& bytes)]) : ResultImage
  (match policy
    [(build_id.Required kind)
      (unless
        (= kind 2)
        (return (Err "static ELF requires an ET_EXEC build ID")))]
    [_ (return (Err "static ELF requires an ET_EXEC build ID"))])
  (let
    [entry : i64 (graph.global g entry-name)]
    (when (< entry 0) (return (Err "missing ELF entry _tl_start")))
    (let
      [section : i64 (array-ref g.symbols.slots entry).section]
      (unless (>= section 0) (return (Err "invalid ELF entry symbol")))
      (graph.root! g section (gc.Entry))
      (try (graph.mark! g)))
    (let
      [p : plan.Plan (try (plan-selected! g entry))]
      [metadata : tables.Tables (try (tables.build g (& p)))]
      [out : (__tl_dyn-array u8) (try (emit g (& p) (& metadata)))]
      (try (verify.structure (& out) (& p)))
      ;; The descriptor stays zero until the complete image has been checked.
      (try (build_id.seal-semantic! (&mut out) policy manifest profile))
      (Ok out))))